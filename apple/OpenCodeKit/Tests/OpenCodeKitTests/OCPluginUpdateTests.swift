import Foundation
import Testing
@testable import OpenCodeKit

@Suite struct OCPluginUpdateTests {
    private let item = OCPlugin(id: "example.plugin", title: "Example", summary: "", source: "",
                                version: "2", target: "example@2", pin: "2", publisher: "", notice: "",
                                previousVersions: [.init(target: "example@1", pin: "1", version: "1")])

    private func file(_ target: String) -> OCFile {
        let text = """
        { "plugins": [
          "unrelated@1",
          { "package": "\(target)", "options": { "ratio": 1.00, "auth": "{env:FIXTURE_TOKEN}" } },
        ] }
        """
        return OCFile(directory: "/fixture", name: "opencode.jsonc", original: Data(text.utf8))
    }

    private func snapshot(_ file: OCFile, target: String, status: String, pin: String? = nil) throws -> OCPluginSnapshot {
        var source: OCValue = ["type": "package", "target": .string(target)]
        if let pin { source["version"] = .string(pin) }
        var row: OCValue = ["source": source, "state": ["status": .string(status)]]
        if status == "active" { row["id"] = .string(item.id) }
        return try OCPluginSnapshot(file: file, rows: [row], declared: file.document.value["plugins"].array,
                                    otherDeclarations: [], serverVersion: "2.7.0")
    }

    @Test func onlyTheExactActiveCandidateConfirmsSuccess() async throws {
        let old = file("example@1"), new = file("example@2")
        let source = try snapshot(old, target: "example@1", status: "active", pin: "1")
        let plan = try OCPluginUpdate(item: item, prior: source)
        var reads = 0
        var writes: [Data] = []
        let result = try await plan.apply(delays: [.zero], read: {
            reads += 1
            return try reads == 1 ? snapshot(new, target: "example@1", status: "active", pin: "1")
                : snapshot(new, target: "example@2", status: "active", pin: "2")
        }, readFile: { new }, write: { _, data in writes.append(data) })
        #expect(result == .updated)
        #expect(reads == 2)
        #expect(writes == [new.original!])
    }

    @Test func failureRestoresExactBytesEvenWhenTheWriteResponseWasLost() async throws {
        let old = file("example@1"), new = file("example@2")
        let source = try snapshot(old, target: "example@1", status: "active", pin: "1")
        let plan = try OCPluginUpdate(item: item, prior: source)
        var server = old
        var writes: [Data] = []
        let result = try await plan.apply(delays: [], read: {
            try server == new ? snapshot(new, target: "example@2", status: "failed")
                : snapshot(old, target: "example@1", status: "active", pin: "1")
        }, readFile: { server }, write: { expected, bytes in
            #expect(expected == server)
            writes.append(bytes)
            server = OCFile(directory: server.directory, name: server.name, original: bytes)
            if writes.count == 1 { throw OCFileSaveUnconfirmed(cause: OCError("Lost response"), attempted: bytes) }
        })
        #expect(result == .restored)
        #expect(server == old)
        #expect(writes == [new.original!, old.original!])
    }

    @Test func rollbackLeavesUnrelatedEditsIntact() async throws {
        let old = file("example@1"), new = file("example@2")
        let source = try snapshot(old, target: "example@1", status: "active", pin: "1")
        let plan = try OCPluginUpdate(item: item, prior: source)
        var server = old
        var writes = 0
        let result = try await plan.apply(delays: [], read: {
            try writes == 1 ? snapshot(server, target: "example@2", status: "failed")
                : snapshot(server, target: "example@1", status: "active", pin: "1")
        }, readFile: { server }, write: { expected, data in
            #expect(expected == server)
            writes += 1
            let text = String(decoding: data, as: UTF8.self)
            server = OCFile(directory: old.directory, name: old.name,
                            original: Data((writes == 1 ? text.replacingOccurrences(of: "unrelated@1", with: "unrelated@3") : text).utf8))
        })
        #expect(result == .restored)
        #expect(writes == 2)
        let config = try server.document
        #expect(config.value["plugins"].array.first?.string == "unrelated@3")
        #expect(config.value["plugins"].array.last?["package"] == "example@1")
        #expect(config.value["plugins"].array.last?["options"]["auth"] == "{env:FIXTURE_TOKEN}")
        #expect(new.original != server.original)
    }

    @Test func twoSuccessiveUpdatesKeepTheOriginalOptionsAndAdvanceOnePinAtATime() async throws {
        let third = OCPlugin(id: item.id, title: item.title, summary: "", source: "",
                             version: "3", target: "example@3", pin: "3", publisher: "", notice: "",
                             previousVersions: [.init(target: "example@2", pin: "2", version: "2")]
                                + (item.previousVersions ?? []))
        var server = file("example@1")
        var writes: [Data] = []
        for candidate in [item, third] {
            let old = try #require(server.document.value["plugins"].array.last?["package"].string)
            let source = try snapshot(server, target: old, status: "active", pin: String(old.suffix(1)))
            let plan = try OCPluginUpdate(item: candidate, prior: source)
            let result = try await plan.apply(delays: [], read: {
                try snapshot(server, target: candidate.target, status: "active", pin: candidate.pin)
            }, readFile: { server }, write: { expected, data in
                #expect(expected == server)
                writes.append(data)
                server = OCFile(directory: expected.directory, name: expected.name, original: data)
            })
            #expect(result == .updated)
        }
        #expect(writes == [file("example@2").original!, file("example@3").original!])
    }

    @Test func unconfirmedOldRuntimeIsNotReportedAsRestored() async throws {
        let old = file("example@1")
        let source = try snapshot(old, target: "example@1", status: "failed")
        let plan = try OCPluginUpdate(item: item, prior: source)
        var server = old
        let result = try await plan.apply(delays: [], read: {
            try snapshot(server, target: server == old ? "example@1" : "example@2", status: "failed")
        }, readFile: { server }, write: { expected, data in
            #expect(expected == server)
            server = OCFile(directory: old.directory, name: old.name, original: data)
        })
        #expect(result == .savedPrevious)
        #expect(server == old)
    }

    @Test func rollbackDoesNotOverwriteAChangeToTheUpdatedPlugin() async throws {
        let old = file("example@1")
        let source = try snapshot(old, target: "example@1", status: "active", pin: "1")
        let plan = try OCPluginUpdate(item: item, prior: source)
        var server = old
        var writes = 0
        await #expect(throws: OCError.self) {
            try await plan.apply(delays: [], read: {
                try snapshot(server, target: "example@2", status: "failed")
            }, readFile: { server }, write: { _, data in
                writes += 1
                let changed = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "FIXTURE_TOKEN", with: "OTHER_TOKEN")
                server = OCFile(directory: old.directory, name: old.name, original: Data(changed.utf8))
            })
        }
        #expect(writes == 1)
        #expect(try server.document.value["plugins"].array.last?["options"]["auth"] == "{env:OTHER_TOKEN}")
    }
}