import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCConnectionRemovalTests {
    private func makeProfile() -> OCBuildProfile {
        OCBuildProfile(info: ["UnboundPublicRepoURL": "https://github.com/example/unbound"],
                       bundleIdentifier: "org.example.unbound")
    }

    private func makePreset(_ profile: OCBuildProfile) throws -> OpenCodeMCPPreset {
        try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "graphban" })
    }

    private func skillMarker(_ preset: OpenCodeMCPPreset, _ profile: OCBuildProfile) throws -> String {
        let source = try #require(preset.skillSource(profile: profile))
        return source.absoluteString
    }

    private func ownCredentials() -> [OCValue] {
        [
            ["id": "cred_mcp", "integrationID": "mcp_fixture", "value": ["type": "oauth", "methodID": "mcp_fixture"]],
            ["id": "cred_identity", "integrationID": "mcp_fixture", "value": ["type": "oauth", "methodID": "identity"]],
            ["id": "cred_provider", "integrationID": "openscale-plan", "value": ["type": "key"]],
        ]
    }

    private func makeInventory() throws -> OCConnectionInventory {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [RemovalWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: session))
        return OCConnectionInventory(api: api, directory: RemovalWire.project)
    }

    @Test func ownServerRemovalDeletesConfigurationBeforeItsOwnSignIn() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let removal = OCConnectionRemoval(global: entry, preset: preset, profile: profile)
        let note = try await inventory.remove(removal)
        #expect(note == nil)
        let state = fixture.state.withLock { $0 }
        let writeIndex = try #require(state.requests.firstIndex(of: "POST /api/experimental/fs/write"))
        let deleteIndex = try #require(state.requests.firstIndex(of: "DELETE /api/credential/cred_mcp"))
        #expect(writeIndex < deleteIndex)
        #expect(!state.requests.contains("DELETE /api/credential/cred_identity"))
        #expect(!state.requests.contains("DELETE /api/credential/cred_provider"))
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["skills"] == .null)
        #expect(state.credentials.compactMap { $0["id"].string } == ["cred_identity", "cred_provider"])
    }

    @Test func runtimeRemovalKeepsConfigSkillAndSignIn() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker])
        }
        let inventory = try makeInventory()
        let server = try OCMCPServer(["name": "graphban", "status": ["status": "connected"], "integrationID": "mcp_fixture"])
        let removal = OCConnectionRemoval(runtime: server, preset: preset, profile: profile)
        let note = try await inventory.remove(removal)
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"]["url"].string == fixture.endpoint)
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func unknownPresetKeepsSignInAndGuideAndSaysSo() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(servers: ["board": RemovalWire.endpoint], credentials: ownCredentials(), skills: [marker])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "board", url: fixture.endpoint, path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: nil, profile: profile))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["board"] == .null)
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func failedConfigurationWriteLeavesEverythingUntouched() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker], failWrites: true)
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let removal = OCConnectionRemoval(global: entry, preset: preset, profile: profile)
        do {
            _ = try await inventory.remove(removal)
            Issue.record("A failed configuration write must not remove the connection.")
        } catch {}
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/experimental/mcp/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"]["url"].string == fixture.endpoint)
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func unconfirmedRemovalKeepsSignInAndSaysSo() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker], failMCPAfterWrite: true)
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let removal = OCConnectionRemoval(global: entry, preset: preset, profile: profile)
        let note = try await inventory.remove(removal)
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["skills"] == .null)
    }

    @Test func anotherServerInThisProjectKeepsSignIn() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker],
                           extraCurrentServers: [["name": "graphban-work", "status": ["status": "connected"], "integrationID": "mcp_fixture"]])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
    }

    @Test func anotherProjectUsingIntegrationKeepsSignIn() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        let other = "/fixture/other"
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker],
                           otherProject: other,
                           otherServers: [["name": "graphban", "status": ["status": "connected"], "integrationID": "mcp_fixture"]],
                           projects: [["id": "other", "canonical": .string(other)]])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
    }

    @Test func anotherProjectGraphbanKeepsSkillSourceAndSignIn() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        let other = "/fixture/other"
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker],
                           otherProject: other,
                           otherConfigServers: ["graphban": RemovalWire.endpoint],
                           projects: [["id": "other", "canonical": .string(other)]])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func loadedWorktreeGraphbanKeepsSignInAndGuide() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        let other = "/fixture/worktree"
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker],
                           otherProject: other,
                           otherConfigServers: ["graphban": RemovalWire.endpoint],
                           loadedLocations: [RemovalWire.project, other])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func failedLoadedLocationReadKeepsSignInAndGuide() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker], failLoadedLocations: true)
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func malformedProjectRowKeepsSignInAndGuide() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker], projects: [["id": "other"]])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func rollbackSurfacesSettingsReadErrorAndStillRemovesRuntime() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(skills: [marker], failConfigRead: true)
        }
        let inventory = try makeInventory()
        let remote = try #require(OCMCPRemote(name: "graphban", address: fixture.endpoint, preset: preset))
        do {
            try await inventory.rollbackAdd(remote, editable: true, preset: preset, profile: profile, skillInserted: true)
            Issue.record("A settings read error must be reported.")
        } catch let error as OCError {
            #expect(error.errorDescription?.contains("settings") == true)
        }
        let state = fixture.state.withLock { $0 }
        #expect(state.runtimeRemoved.contains("graphban"))
        let after = try OCJSONDocument(state.contents).value
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func rollbackSurfacesRuntimeReadErrorAndStillCleansGuide() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(skills: [marker], failMCP: true)
        }
        let inventory = try makeInventory()
        let remote = try #require(OCMCPRemote(name: "graphban", address: fixture.endpoint, preset: preset))
        do {
            try await inventory.rollbackAdd(remote, editable: true, preset: preset, profile: profile, skillInserted: true)
            Issue.record("A runtime read error must be reported.")
        } catch let error as OCError {
            #expect(error.errorDescription?.contains("OpenCode") == true)
        }
        let state = fixture.state.withLock { $0 }
        #expect(state.writes == 2)
        let after = try OCJSONDocument(state.contents).value
        #expect(after["skills"] == .null)
    }

    @Test func rollbackStillRemovesRuntimeWhenSettingsEntryCannotBeRemoved() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(skills: [marker])
            var info = try OCJSONDocument($0.contents).value
            var mcp = info["mcp"].object
            var servers = mcp["servers"]?.object ?? [:]
            var row = servers["graphban"]?.object ?? [:]
            row["enabled"] = true
            servers["graphban"] = .object(row)
            mcp["servers"] = .object(servers)
            info["mcp"] = .object(mcp)
            $0.contents = try JSONEncoder().encode(info)
        }
        let inventory = try makeInventory()
        let remote = try #require(OCMCPRemote(name: "graphban", address: fixture.endpoint, preset: preset))
        do {
            try await inventory.rollbackAdd(remote, editable: true, preset: preset, profile: profile, skillInserted: true)
            Issue.record("An unfinished connection left in settings must be reported.")
        } catch let error as OCError {
            #expect(error.errorDescription?.contains("still in OpenCode’s settings") == true)
        }
        let state = fixture.state.withLock { $0 }
        #expect(state.runtimeRemoved.contains("graphban"))
        let after = try OCJSONDocument(state.contents).value
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func failedCredentialReadKeepsSignIn() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: ownCredentials(), skills: [marker], failCredentialRead: true)
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
    }

    @Test func failedServerOrProjectReadKeepsSignIn() async throws {
        for failProject in [false, true] {
            let fixture = RemovalWire.self
            let profile = makeProfile()
            let preset = try makePreset(profile)
            let marker = try skillMarker(preset, profile)
            try fixture.state.withLock {
                $0 = try .init(credentials: ownCredentials(), skills: [marker],
                               failMCPAfterWrite: !failProject, failProject: failProject)
            }
            let inventory = try makeInventory()
            let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
            let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
            #expect(note == OCConnectionInventory.keptSignInNote)
            let state = fixture.state.withLock { $0 }
            #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
            #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        }
    }

    @Test func twoGraphbanConnectionsKeepTheSharedMarkerUntilTheLastGoes() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(servers: ["graphban": RemovalWire.endpoint, "graphban-2": RemovalWire.endpoint],
                           credentials: ownCredentials(), skills: [marker])
        }
        let inventory = try makeInventory()
        let second = OCGlobalMCPEntry(name: "graphban-2", url: fixture.endpoint, path: fixture.file)
        let firstNote = try await inventory.remove(OCConnectionRemoval(global: second, preset: preset, profile: profile))
        #expect(firstNote == OCConnectionInventory.keptSignInNote)
        var state = fixture.state.withLock { $0 }
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        var after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban-2"] == .null)
        #expect(after["skills"].array.contains(.string(marker)))

        let first = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let lastNote = try await inventory.remove(OCConnectionRemoval(global: first, preset: preset, profile: profile))
        #expect(lastNote == nil)
        state = fixture.state.withLock { $0 }
        after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["mcp"]["servers"]["graphban-2"] == .null)
        #expect(after["skills"] == .null)
        #expect(state.credentials.compactMap { $0["id"].string } == ["cred_identity", "cred_provider"])
    }

    @Test func skillSourceStaysWhileAnotherGraphbanRemainsAndHandAddedLinkStays() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        let plain = "https://raw.githubusercontent.com/example/unbound/\(OpenCodeMCPPreset.graphbanSkillRevision)/docs/graphban-skill"
        try fixture.state.withLock {
            $0 = try .init(servers: ["graphban": RemovalWire.endpoint, "graphban-2": RemovalWire.endpoint],
                           credentials: [credential("cred_mcp")], skills: [marker, plain])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        _ = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        let after = try OCJSONDocument(fixture.state.withLock { $0 }.contents).value
        let skills = after["skills"].array.compactMap(\.string)
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["mcp"]["servers"]["graphban-2"] != .null)
        #expect(skills == [marker, plain])
    }

    @Test func handAddedSkillLinkStaysWhenLastConnectionGoes() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        let plain = "https://raw.githubusercontent.com/example/unbound/\(OpenCodeMCPPreset.graphbanSkillRevision)/docs/graphban-skill"
        try fixture.state.withLock {
            $0 = try .init(credentials: [credential("cred_mcp")], skills: [plain, marker])
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        _ = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
        let after = try OCJSONDocument(fixture.state.withLock { $0 }.contents).value
        #expect(after["skills"].array.compactMap(\.string) == [plain])
    }

    @Test func skillCleanupFailureReportsAndKeepsSignIn() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: [credential("cred_mcp")], skills: [marker], failWritesAfterFirst: true)
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        do {
            _ = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
            Issue.record("A failed skill cleanup must be reported.")
        } catch let error as OCError {
            #expect(error.errorDescription?.contains("skill source could not be removed") == true)
        }
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["skills"].array.contains(.string(marker)))
    }

    @Test func signInDeleteFailureReportsAndLeavesIt() async throws {
        let fixture = RemovalWire.self
        let profile = makeProfile()
        let preset = try makePreset(profile)
        let marker = try skillMarker(preset, profile)
        try fixture.state.withLock {
            $0 = try .init(credentials: [credential("cred_mcp")], skills: [marker], failDeletes: true)
        }
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        do {
            _ = try await inventory.remove(OCConnectionRemoval(global: entry, preset: preset, profile: profile))
            Issue.record("A failed sign-in delete must be reported.")
        } catch let error as OCError {
            #expect(error.errorDescription?.contains("saved sign-in could not be removed") == true)
        }
        let state = fixture.state.withLock { $0 }
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["skills"] == .null)
    }

    @Test func hostedConnectionRemovalLeavesItsStoredSignInAlone() async throws {
        let fixture = RemovalWire.self
        try fixture.state.withLock {
            $0 = try .init(servers: ["figma": "https://mcp.figma.com/mcp"],
                           credentials: [credential("cred_figma", integration: "mcp_figma")], skills: [])
        }
        let figma = try #require(OpenCodeMCPPreset.all.first { $0.id == "figma" })
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "figma", url: "https://mcp.figma.com/mcp", path: fixture.file)
        let note = try await inventory.remove(OCConnectionRemoval(global: entry, preset: figma))
        #expect(note == OCConnectionInventory.keptSignInNote)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_figma" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["figma"] == .null)
    }

    private func credential(_ id: String, integration: String = "mcp_fixture") -> OCValue {
        ["id": .string(id), "integrationID": .string(integration),
         "value": ["type": "oauth", "methodID": .string(integration)]]
    }
}

private final class RemovalWire: URLProtocol {
    struct State: Sendable {
        var contents: Data
        var credentials: [OCValue]
        var extraCurrentServers: [OCValue]
        var otherProject: String?
        var otherServers: [OCValue]
        var otherConfigServers: [String: String]
        var projects: [OCValue]
        var loadedLocations: [String]
        var failWrites: Bool
        var failWritesAfterFirst: Bool
        var failDeletes: Bool
        var failMCP: Bool
        var failMCPAfterWrite: Bool
        var failProject: Bool
        var failLoadedLocations: Bool
        var failCredentialRead: Bool
        var failConfigRead: Bool
        var runtimeRemoved: Set<String>
        var writes = 0
        var requests: [String] = []

        init(servers: [String: String] = ["graphban": RemovalWire.endpoint],
             credentials: [OCValue] = [], skills: [String] = [],
             extraCurrentServers: [OCValue] = [], otherProject: String? = nil, otherServers: [OCValue] = [],
             otherConfigServers: [String: String] = [:],
             projects: [OCValue] = [], loadedLocations: [String]? = nil,
             failWrites: Bool = false, failWritesAfterFirst: Bool = false,
             failDeletes: Bool = false, failMCP: Bool = false, failMCPAfterWrite: Bool = false,
             failProject: Bool = false, failLoadedLocations: Bool = false,
             failCredentialRead: Bool = false, failConfigRead: Bool = false) throws {
            let entries: [String: OCValue] = servers.mapValues { url -> OCValue in
                ["type": "remote", "url": .string(url)]
            }
            let config: OCValue = [
                "mcp": ["servers": .object(entries)],
                "skills": .array(skills.map { OCValue.string($0) }),
            ]
            self.contents = try JSONEncoder().encode(config)
            self.credentials = credentials
            self.extraCurrentServers = extraCurrentServers
            self.otherProject = otherProject
            self.otherServers = otherServers
            self.otherConfigServers = otherConfigServers
            self.projects = projects
            self.loadedLocations = loadedLocations ?? [RemovalWire.project]
            self.failWrites = failWrites
            self.failWritesAfterFirst = failWritesAfterFirst
            self.failDeletes = failDeletes
            self.failMCP = failMCP
            self.failMCPAfterWrite = failMCPAfterWrite
            self.failProject = failProject
            self.failLoadedLocations = failLoadedLocations
            self.failCredentialRead = failCredentialRead
            self.failConfigRead = failConfigRead
            self.runtimeRemoved = []
        }
    }

    static let endpoint = "https://graphban.example.org/api/mcp"
    static let root = "/fixture/.config/opencode"
    static let file = root + "/opencode.jsonc"
    static let project = "/fixture/project"
    static let state = Mutex(try! State())

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "fixture.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let directory = query.first { $0.name == "location[directory]" }?.value
            let method = request.httpMethod ?? "GET"
            let (status, bytes) = try Self.state.withLock { state -> (Int, Data) in
                state.requests.append("\(method) \(url.path)")
                switch (method, url.path) {
                case ("GET", "/api/project"):
                    if state.failProject { return (500, Data()) }
                    return (200, try JSONEncoder().encode(OCValue.array(state.projects)))
                case ("GET", "/api/debug/location"):
                    if state.failLoadedLocations { return (500, Data()) }
                    let rows: [OCValue] = state.loadedLocations.map { ["directory": .string($0)] }
                    return (200, try JSONEncoder().encode(OCValue.array(rows)))
                case ("GET", "/api/config"):
                    if state.failConfigRead { return (500, Data()) }
                    var info = try OCJSONDocument(state.contents).value
                    if directory == state.otherProject, !state.otherConfigServers.isEmpty {
                        var mcp = info["mcp"].object
                        var servers = mcp["servers"]?.object ?? [:]
                        for (name, url) in state.otherConfigServers {
                            let row: OCValue = ["type": "remote", "url": .string(url)]
                            servers[name] = row
                        }
                        mcp["servers"] = .object(servers)
                        info["mcp"] = .object(mcp)
                    }
                    let docs: OCValue = [
                        ["type": "directory", "path": .string(Self.root)],
                        ["type": "document", "path": .string(Self.file), "info": info],
                    ]
                    return (200, try JSONEncoder().encode(docs))
                case ("GET", "/api/fs/read/opencode.jsonc"):
                    return (200, state.contents)
                case ("POST", "/api/experimental/fs/write"):
                    if state.failWrites || (state.failWritesAfterFirst && state.writes >= 1) { return (500, Data()) }
                    guard query.contains(URLQueryItem(name: "path", value: "opencode.jsonc")),
                          let newContents = try requestBody() else { return (500, Data()) }
                    state.contents = newContents
                    state.writes += 1
                    return (204, Data())
                case ("DELETE", let path) where path.hasPrefix("/api/experimental/mcp/"):
                    let name = String(path.dropFirst("/api/experimental/mcp/".count))
                    state.runtimeRemoved.insert(name)
                    return (204, Data())
                case ("GET", "/api/mcp"):
                    let target = directory ?? Self.project
                    if state.failMCP || (state.failMCPAfterWrite && state.writes > 0) { return (500, Data()) }
                    var rows: [OCValue] = []
                    if target == Self.project || target == state.otherProject {
                        let servers = try OCJSONDocument(state.contents).value["mcp"]["servers"].object
                        rows = servers.keys.sorted().filter { !state.runtimeRemoved.contains($0) }.map { name -> OCValue in
                            ["name": .string(name), "status": ["status": "connected"],
                             "integrationID": .string(name == "figma" ? "mcp_figma" : "mcp_fixture")]
                        }
                    }
                    if target == Self.project { rows += state.extraCurrentServers }
                    if target == state.otherProject {
                        rows += state.otherConfigServers.keys.map { name -> OCValue in
                            ["name": .string(name), "status": ["status": "connected"], "integrationID": "mcp_fixture"]
                        }
                        rows += state.otherServers
                    }
                    let value: OCValue = ["data": .array(rows), "location": ["directory": .string(target)]]
                    return (200, try JSONEncoder().encode(value))
                case ("GET", "/api/credential"):
                    if state.failCredentialRead { return (500, Data()) }
                    let value: OCValue = ["data": .array(state.credentials)]
                    return (200, try JSONEncoder().encode(value))
                case ("DELETE", let path) where path.hasPrefix("/api/credential/"):
                    if state.failDeletes { return (500, Data()) }
                    let id = String(path.dropFirst("/api/credential/".count))
                    state.credentials.removeAll { $0["id"].string == id }
                    return (204, Data())
                default:
                    return (404, Data())
                }
            }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !bytes.isEmpty { client?.urlProtocol(self, didLoad: bytes) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func requestBody() throws -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(count))
        }
    }
}
