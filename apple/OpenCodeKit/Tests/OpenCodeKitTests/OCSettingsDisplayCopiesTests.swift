import Foundation
import Testing
@testable import OpenCodeKit

struct OCSettingsDisplayCopiesTests {
    private struct Snapshot: OCSettingsDisplaySnapshot, Equatable {
        let name: String
    }

    private func scope(server: String = "server/one", pairing: String = "pairing-one",
                       surface: String = "models", directory: String? = "/private/project") -> OCSettingsDisplayCopies.Key {
        .init(server: server, pairing: pairing, surface: surface, directory: directory)
    }

    @Test func copySurvivesReopeningWithPrivateNames() async throws {
        let (root, cache) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }

        await cache.save(Snapshot(name: "First"), for: scope())
        let expected = Snapshot(name: "Verified live result")
        await cache.save(expected, for: scope())

        let reopened = OCSettingsDisplayCopies(directory: root)
        #expect(await reopened.load(Snapshot.self, for: scope()) == expected)
        let folders = try children(of: root)
        #expect(folders.count == 1)
        let folder = try #require(folders.first)
        let contents = try children(of: folder)
        #expect(contents.count == 1)
        let file = try #require(contents.first)
        #expect(folder.lastPathComponent.count == 64)
        #expect(file.deletingPathExtension().lastPathComponent.count == 64)
        #expect(file.pathExtension == "json")
        #if os(macOS)
        let files = FileManager.default
        let rootAttributes = try files.attributesOfItem(atPath: root.path)
        let folderAttributes = try files.attributesOfItem(atPath: folder.path)
        let fileAttributes = try files.attributesOfItem(atPath: file.path)
        #expect((rootAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect((folderAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect((fileAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #endif
    }

    @Test func copiesNeverCrossScopeBoundaries() async {
        let (root, cache) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = [scope(server: "server/two"), scope(pairing: "pairing-two"), scope(surface: "plans"),
                    scope(directory: nil), scope(directory: ""), scope(directory: "/other")]
        await cache.save(Snapshot(name: "Private"), for: scope())
        for key in keys {
            #expect(await cache.load(Snapshot.self, for: key) == nil)
        }

        let colonInPairing = scope(pairing: "a:b", surface: "c")
        let colonInSurface = scope(pairing: "a", surface: "b:c")
        await cache.save(Snapshot(name: "Unambiguous"), for: colonInPairing)
        #expect(await cache.load(Snapshot.self, for: colonInSurface) == nil)
        await cache.save(Snapshot(name: "Server-wide"), for: scope(directory: nil))
        #expect(await cache.load(Snapshot.self, for: scope(directory: "")) == nil)
    }

    @Test func purgeClearsEveryPairingForOnlyThatServerAndRejectsOldTickets() async throws {
        let (root, cache) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let secondPairing = scope(pairing: "other")
        let otherServer = scope(server: "server/two")
        let value = Snapshot(name: "Saved")
        for key in [scope(), secondPairing, otherServer] {
            await cache.save(value, for: key)
        }
        let pending = await cache.begin(Snapshot.self, for: secondPairing)
        let unrelated = await cache.begin(Snapshot.self, for: otherServer)
        let old = try #require(pending.ticket)
        let stillCurrent = try #require(unrelated.ticket)

        await cache.remove(server: "server/one")
        await cache.save(value, for: secondPairing, ticket: old)
        let newValue = Snapshot(name: "Unaffected refresh")
        await cache.save(newValue, for: otherServer, ticket: stillCurrent)

        let reopened = OCSettingsDisplayCopies(directory: root)
        #expect(await reopened.load(Snapshot.self, for: scope()) == nil)
        #expect(await reopened.load(Snapshot.self, for: secondPairing) == nil)
        #expect(await reopened.load(Snapshot.self, for: otherServer) == newValue)

        let fresh = await cache.begin(Snapshot.self, for: secondPairing)
        #expect(fresh.snapshot == nil)
        await cache.save(value, for: secondPairing, ticket: try #require(fresh.ticket))
        #expect(await cache.load(Snapshot.self, for: secondPairing) == value)
    }

    @Test func aNewRefreshSupersedesOldTicketsAndTicketsAreBoundToTheirKey() async throws {
        let (root, cache) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = scope()
        let other = scope(directory: "/other")
        let original = Snapshot(name: "Previous confirmed result")
        await cache.save(original, for: key)
        let first = await cache.begin(Snapshot.self, for: key)
        let second = await cache.begin(Snapshot.self, for: key)
        #expect(first.snapshot == original)
        #expect(second.snapshot == original)
        let firstTicket = try #require(first.ticket)
        let secondTicket = try #require(second.ticket)
        let newest = Snapshot(name: "Newest")
        await cache.save(newest, for: other, ticket: secondTicket)
        #expect(await cache.load(Snapshot.self, for: other) == nil)
        await cache.save(newest, for: key, ticket: secondTicket)
        await cache.save(original, for: key, ticket: firstTicket)
        await cache.save(original, for: key, ticket: secondTicket)
        #expect(await cache.load(Snapshot.self, for: key) == newest)
    }

    @Test func aCancelledRefreshCannotOverwriteAConfirmedCopy() async throws {
        let (root, cache) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = scope()
        let confirmed = Snapshot(name: "Confirmed")
        let abandoned = Snapshot(name: "Abandoned")
        await cache.save(confirmed, for: key)
        let first = await cache.begin(Snapshot.self, for: key)
        let firstTicket = try #require(first.ticket)
        await cache.cancel(firstTicket)
        await cache.save(abandoned, for: key, ticket: firstTicket)

        let second = await cache.begin(Snapshot.self, for: key)
        let secondTicket = try #require(second.ticket)
        let cancelled = Task {
            withUnsafeCurrentTask { task in
                if let task { task.cancel() }
            }
            await cache.save(abandoned, for: key, ticket: secondTicket)
        }
        await cancelled.value
        #expect(await cache.load(Snapshot.self, for: key) == confirmed)
    }

    @Test func aDirectSaveSupersedesAnInFlightRefresh() async throws {
        let (root, cache) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = scope()
        let pending = await cache.begin(Snapshot.self, for: key)
        let old = try #require(pending.ticket)
        let confirmed = Snapshot(name: "Saved after a change")
        await cache.save(confirmed, for: key)
        await cache.save(Snapshot(name: "Read before the change"), for: key, ticket: old)
        #expect(await cache.load(Snapshot.self, for: key) == confirmed)
    }

    @Test func invalidFormatAndOversizedCopiesAreCacheMisses() async throws {
        let (root, cache) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = scope()
        let confirmed = Snapshot(name: "Confirmed")
        await cache.save(confirmed, for: key)
        await cache.save(Snapshot(name: String(repeating: "x", count: 2_000_000)), for: key)
        #expect(await cache.load(Snapshot.self, for: key) == confirmed)

        let folder = try #require(try children(of: root).first)
        let file = try #require(try children(of: folder).first)
        try Data(#"{"format": 999, "snapshot": {"name": "Future copy"}}"#.utf8).write(to: file)
        #expect(await cache.load(Snapshot.self, for: key) == nil)
        try Data(repeating: 0x20, count: 2_000_000).write(to: file)
        #expect(await cache.load(Snapshot.self, for: key) == nil)
    }

    @Test func retentionIsBoundedAcrossServers() async throws {
        let (root, cache) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let small = Snapshot(name: "Small")
        for index in 0..<50 {
            await cache.save(small, for: scope(server: "server/\(index)"))
        }
        let folders = try children(of: root)
        #expect(folders.count == 48)
        for folder in folders {
            #expect(try children(of: folder).count == 1)
        }
        #expect(await cache.load(Snapshot.self, for: scope(server: "server/49")) == small)

        let large = Snapshot(name: String(repeating: "x", count: 900_000))
        for index in 0..<14 {
            await cache.save(large, for: scope(server: "large/\(index)"))
        }
        let files = try children(of: root).flatMap { try children(of: $0) }
        let sizes = try files.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        #expect(sizes.reduce(0, +) <= 12_000_000)
        #expect(await cache.load(Snapshot.self, for: scope(server: "large/13")) == large)
    }

    private func fixture() -> (URL, OCSettingsDisplayCopies) {
        let root = FileManager.default.temporaryDirectory.appending(component: "settings-display-copies-\(UUID())")
        return (root, OCSettingsDisplayCopies(directory: root))
    }

    private func children(of folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    }
}
