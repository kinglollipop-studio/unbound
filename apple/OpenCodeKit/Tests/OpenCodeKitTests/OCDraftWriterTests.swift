import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor
struct OCDraftWriterTests {
    @Test func unchangedSnapshotIsNotReencodedAndKeepsTheLegacyBytes() throws {
        try inScratch { path in
            let writes = Mutex(0)
            let writer = OCDraftWriter(path: path) { draft, path in
                #expect(!Thread.isMainThread)
                writes.withLock { $0 += 1 }
                try draft.store(at: path)
            }
            let file = OCComposeFile(name: "fixture.bin", mime: "application/octet-stream", data: Data([1, 2, 3]))
            let draft = OCDraftFile(text: "Keep this", files: [file],
                                    pending: .init(id: "msg_fixture", text: "Queued text", files: [file]))
            let first = writer.commit(draft)
            try first.saved.get()
            let second = writer.commit(draft)
            try second.saved.get()
            #expect(writes.withLock { $0 } == 1)

            // The old reader required inline Data, including in the outbox.
            struct LegacyFile: Decodable { let id: UUID; let name: String; let mime: String; let data: Data }
            struct LegacyOutgoing: Decodable { let files: [LegacyFile] }
            struct LegacyDraft: Decodable { let text: String; let files: [LegacyFile]; let pending: LegacyOutgoing }
            let bytes = try Data(contentsOf: path)
            let old = try JSONDecoder().decode(LegacyDraft.self, from: bytes)
            #expect(old.text == "Keep this")
            #expect(old.files.first?.data == Data([1, 2, 3]) && old.files.first?.id == file.id)
            #expect(old.pending.files.first?.data == Data([1, 2, 3]))
            #expect(try JSONDecoder().decode(OCDraftFile.self, from: bytes) == draft)
        }
    }

    @Test func anInFlightCheckpointCoalescesToLatestAndBeforeTheNextBarrier() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "draft.json")
        let writes = Mutex<[String]>([])
        let release = DispatchSemaphore(value: 0)
        let started = Mutex(false)
        let writer = OCDraftWriter(path: path) { draft, path in
            #expect(!Thread.isMainThread)
            if draft.text == "first" {
                started.withLock { $0 = true }
                guard release.wait(timeout: .now() + .seconds(5)) == .success else { throw CocoaError(.fileWriteUnknown) }
            }
            writes.withLock { $0.append(draft.text) }
            try draft.store(at: path)
        }
        writer.enqueue(.init(text: "first"))
        let deadline = ContinuousClock.now + .seconds(5)
        while !started.withLock({ $0 }) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        writer.enqueue(.init()) // This superseded deletion must never reach disk.
        writer.enqueue(.init(text: "latest"))
        release.signal()
        let barrier = writer.commit(.init(text: "durable"))
        try barrier.saved.get()
        #expect(writes.withLock { $0 } == ["first", "latest", "durable"])
        #expect(try writer.load()?.text == "durable")

        writer.enqueue(.init())
        try writer.commit(.init(text: "new after deletion")).saved.get()
        #expect(writes.withLock { $0 } == ["first", "latest", "durable", "", "new after deletion"])
        #expect(try writer.load()?.text == "new after deletion")
    }

    @Test func reopeningImmediatelyWaitsForAnEnqueuedCheckpoint() throws {
        try inScratch { path in
            let original = OCDraftWriter.scoped(to: path)
            original.enqueue(.init(text: "latest on exit"))
            let reopened = OCDraftWriter.scoped(to: path)
            let loaded = try reopened.load()
            #expect(loaded?.text == "latest on exit")
            reopened.enqueue(.init())
            OCDraftWriter.finishWrites()
            #expect(!FileManager.default.fileExists(atPath: path.path))
        }
    }

    @Test func reopeningUsesTheLatestAcceptedDraftWhileAnOlderWriteIsGated() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "draft.json")
        let started = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let gateExpired = Mutex(false)
        let writer = OCDraftWriter(path: path) { draft, path in
            if draft.text == "older" {
                started.withLock { $0 = true }
                if release.wait(timeout: .now() + .seconds(3)) == .timedOut {
                    gateExpired.withLock { $0 = true }
                }
            }
            try draft.store(at: path)
        }
        defer { release.signal(); writer.drain() }
        writer.enqueue(.init(text: "older"))
        let deadline = ContinuousClock.now + .seconds(3)
        while !started.withLock({ $0 }) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        let latest = OCDraftFile(text: "Latest", files: [
            .init(name: "fixture.bin", mime: "application/octet-stream", data: Data([1, 2, 3])),
        ])
        writer.enqueue(latest)
        let opening = try writer.open()
        #expect(opening.draft == latest && opening.awaitingDisk)
        #expect(!gateExpired.withLock { $0 }, "Opening must return before the disk write can finish.")
        release.signal()
        #expect(try writer.load() == latest)
    }

    @Test func aFailedCheckpointRemainsAvailableAfterItsChatReleasesTheWriter() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let blocked = folder.appending(path: "blocked")
        let path = blocked.appending(path: "draft.json")
        // A file where the parent directory should be makes creating the draft fail.
        try Data([0]).write(to: blocked)
        let draft = OCDraftFile(text: "Not on disk yet")
        var original: OCDraftWriter? = OCDraftWriter.scoped(to: path)
        let result: OCDraftWriter.WriteResult = await withCheckedContinuation { continuation in
            original?.enqueue(draft) { result in continuation.resume(returning: result) }
        }
        #expect(throws: (any Error).self) { try result.saved.get() }
        original = nil

        let reopened = OCDraftWriter.scoped(to: path)
        let opening = try reopened.open()
        #expect(opening.draft == draft && opening.awaitingDisk && reopened.checkpointFailed)
        try FileManager.default.removeItem(at: blocked)
        try reopened.commit(draft).saved.get()
        #expect(!reopened.checkpointFailed)
        #expect(try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: path)) == draft)
    }

    @Test func aFailedTransactionalSaveCannotReplaceTheAcceptedCheckpointOnReopen() throws {
        try inScratch { path in
            let writer = OCDraftWriter(path: path) { draft, path in
                if draft.pending != nil { throw CocoaError(.fileWriteUnknown) }
                try draft.store(at: path)
            }
            let accepted = OCDraftFile(text: "Unsent words")
            writer.enqueue(accepted)
            let unpublished = OCDraftFile(pending: .init(id: "msg_fixture", text: "Unsent words", files: []))
            let outcome = writer.commit(unpublished)
            #expect(throws: (any Error).self) { try outcome.saved.get() }
            let opening = try writer.open()
            #expect(opening.draft == accepted)
        }
    }

    @Test func quitRetriesTheLatestFailedCheckpointWithoutTouchingOtherDrafts() throws {
        try inScratch { root in
            let blocked = root.appending(path: "blocked")
            let path = blocked.appending(path: "draft.json")
            let neighborPath = root.appending(path: "neighbor.json")
            let profile = UUID().uuidString
            let writer = OCDraftWriter.scoped(to: path, profile: profile)
            let neighbor = OCDraftWriter.scoped(to: neighborPath, profile: profile + "-other")
            try neighbor.commit(.init(text: "Different pairing")).saved.get()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data([0]).write(to: blocked)
            writer.enqueue(.init(text: "First failed edit"))
            writer.drain()
            #expect(writer.checkpointFailed)
            writer.enqueue(.init(text: "Latest failed edit"))
            writer.drain()
            try FileManager.default.removeItem(at: blocked)
            OCDraftWriter.finishWrites()
            #expect(!writer.checkpointFailed)
            let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: path))
            let untouched = try neighbor.load()
            #expect(saved.text == "Latest failed edit")
            #expect(untouched?.text == "Different pairing")
        }
    }

    @Test(arguments: [false, true])
    func aPendingHeldRecoveryKeepsTheFirstObservation(reopensAfterMove: Bool) async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "profile/Unsent/draft.json")
        let started = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let gateExpired = Mutex(false)
        let writer = OCDraftWriter(path: path) { draft, path in
            if draft.text == "blocker" {
                started.withLock { $0 = true }
                if release.wait(timeout: .now() + .seconds(10)) == .timedOut {
                    gateExpired.withLock { $0 = true }
                }
            }
            try draft.store(at: path)
        }
        defer { release.signal(); writer.drain() }
        writer.enqueue(.init(text: "blocker"))
        let deadline = ContinuousClock.now + .seconds(10)
        while !started.withLock({ $0 }) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        let held = OCOutgoing(id: "msg_parked", text: "Held words.", files: [])
        let draft = OCDraftFile(text: "Ordinary draft.", heldReturn: held)
        let original = OCParkedTakeBack(sessionID: "session-source", observedProjectID: "project_source",
                                        observedLocation: ["directory": "/fixture/source"], draft: held)
        let moved = OCParkedTakeBack(sessionID: "session-source", observedProjectID: nil,
                                     observedLocation: ["directory": "/fixture/destination"], draft: held)
        let latest = OCDraftFile(text: "Latest ordinary draft.", heldReturn: reopensAfterMove ? held : nil)
        writer.enqueue(draft, recovery: original)
        writer.enqueue(latest, recovery: reopensAfterMove ? moved : nil)
        release.signal()
        writer.drain()
        try #require(!gateExpired.withLock { $0 })
        #expect(try writer.load() == latest)
        let copies = try OCParkedTakeBack.load(for: path)
        #expect(copies.count == 1)
        let recovery = try #require(copies.first)
        #expect(recovery.sessionID == original.sessionID)
        #expect(recovery.observedProjectID == original.observedProjectID)
        #expect(recovery.observedLocation == original.observedLocation)
        #expect(recovery.draft == original.draft)
    }

    @Test func inactiveRetryDoesNotReplaceANewerAcceptedSnapshot() throws {
        try inScratch { root in
            let blocked = root.appending(path: "blocked")
            let path = blocked.appending(path: "draft.json")
            let profile = UUID().uuidString
            let writer = OCDraftWriter.scoped(to: path, profile: profile)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data([0]).write(to: blocked)
            writer.enqueue(.init(text: "Old failed checkpoint"))
            writer.drain()
            #expect(writer.checkpointFailed)
            try FileManager.default.removeItem(at: blocked)
            writer.enqueue(.init(text: "New checkpoint"))
            OCDraftWriter.retryFailed()
            writer.drain()
            let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: path))
            #expect(saved.text == "New checkpoint" && !writer.checkpointFailed)
        }
    }

    private func inScratch(_ body: (URL) throws -> Void) throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder.appending(path: "draft.json"))
    }

    private func scratchFolder() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: "draft-writer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
