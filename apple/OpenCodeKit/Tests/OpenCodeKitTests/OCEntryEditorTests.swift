import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized) @MainActor
struct OCEntryEditorTests {
    @Test func aChildSessionCannotChangeCoordinatorEntries() async throws {
        let api = try fixture(parent: "ses_parent")
        let access = OCCoordinatorEntries(api: api, sessionID: "ses_fixture", isCurrent: { true })

        await #expect(throws: OCError.self) { try await access.checkMainSession() }
        await #expect(throws: OCError.self) { try await access.put("Synthetic coordinator guidance") }
        await #expect(throws: OCError.self) { try await access.remove() }

        #expect(EntryProtocol.state.withLock { $0.trace } == [
            "GET /api/session/ses_fixture", "GET /api/session/ses_fixture", "GET /api/session/ses_fixture"
        ])
    }

    @Test func changingServerDuringOwnershipCheckPreventsAWriteWithTheSameSessionID() async throws {
        let api = try fixture(held: true)
        let scope = ScopeProbe(active: api.scopeID)
        let access = OCCoordinatorEntries(api: api, sessionID: "ses_fixture") { scope.active == api.scopeID }
        let pending = Task { try await access.put("Synthetic coordinator guidance") }
        defer {
            pending.cancel()
            EntryProtocol.release()
        }
        try await waitForOwnershipRead()
        scope.active = UUID()
        EntryProtocol.release()
        do {
            try await pending.value
            Issue.record("A stale editor issued a write.")
        } catch is CancellationError {
            // The native session identity did not change. Its paired server did.
        }
        await #expect(throws: CancellationError.self) { try await access.remove() }
        #expect(EntryProtocol.state.withLock { $0.trace } == ["GET /api/session/ses_fixture"])
    }

    @Test func parentIsRevalidatedBeforeEveryNativeMutation() async throws {
        let api = try fixture()
        let access = OCCoordinatorEntries(api: api, sessionID: "ses_fixture", isCurrent: { true })
        try await access.put("Synthetic coordinator guidance")
        EntryProtocol.state.withLock { $0.parent = "ses_other" }
        await #expect(throws: OCError.self) { try await access.remove() }
        EntryProtocol.state.withLock { $0.parent = nil }
        try await access.remove()
        #expect(EntryProtocol.state.withLock { $0.trace } == [
            "GET /api/session/ses_fixture",
            "PUT /api/experimental/session/ses_fixture/instructions/entries/channel-coordinator",
            "GET /api/session/ses_fixture",
            "GET /api/session/ses_fixture",
            "DELETE /api/experimental/session/ses_fixture/instructions/entries/channel-coordinator"
        ])
    }

    /// The check comes after the session is read, so nothing slow stands between it and the write.
    @Test func aChangeFromAnotherDeviceStopsTheWrite() async throws {
        let api = try fixture()
        let access = OCCoordinatorEntries(api: api, sessionID: "ses_fixture", isCurrent: { true })
        EntryProtocol.state.withLock { $0.entry = "Theirs" }
        await #expect(throws: OCCoordinatorEntries.Changed.self) {
            try await access.put("Mine") { try await access.expect(.string("Before")) }
        }
        await #expect(throws: OCCoordinatorEntries.Changed.self) {
            try await access.remove { try await access.expect(.string("Before")) }
        }
        #expect(EntryProtocol.state.withLock { $0.trace }.allSatisfy { $0.hasPrefix("GET ") })
        try await access.put("Mine") { try await access.expect(.string("Theirs")) }
        #expect(EntryProtocol.state.withLock { $0.trace }.suffix(3) == [
            "GET /api/session/ses_fixture",
            "GET /api/experimental/session/ses_fixture/instructions/entries",
            "PUT /api/experimental/session/ses_fixture/instructions/entries/channel-coordinator"
        ])
    }

    @Test func instructionByteLimitUsesTheNativeJsonValueSize() {
        let payload = String(repeating: "/", count: OCCoordinatorEntries.maxValueBytes - 2)
        #expect(OCCoordinatorEntries.encodedSize(payload) == OCCoordinatorEntries.maxValueBytes)
        #expect(OCCoordinatorEntries.encodedSize("\n") == 4)
    }

    @Test func clearingDraftAndRemovingOrResolvingConflictClearsUnsentDraft() {
        let key = OCEntryDraft.Key(server: UUID(), sessionID: "ses_fixture")
        defer { OCUnsent.keep(nil as OCEntryDraft?, for: key) }

        var draft = OCEntryDraft(text: "", baseline: .string("Saved instructions"))
        draft.sync(for: key)
        #expect(OCUnsent.value(key, as: OCEntryDraft.self) == draft)

        draft.baseline = nil
        draft.text = ""
        draft.sync(for: key)
        #expect(OCUnsent.value(key, as: OCEntryDraft.self) == nil)

        draft = OCEntryDraft(text: "", baseline: .string("Saved instructions"))
        draft.sync(for: key)
        draft.useRemote(nil, for: key)
        #expect(draft == OCEntryDraft(text: "", baseline: nil))
        #expect(OCUnsent.value(key, as: OCEntryDraft.self) == nil)

        draft = OCEntryDraft(text: "Same text", baseline: .string("Old text"))
        draft.sync(for: key)
        let keptSame = draft.keepMine(against: .string("Same text"), for: key)
        #expect(!keptSame)
        #expect(OCUnsent.value(key, as: OCEntryDraft.self) == nil)

        draft = OCEntryDraft(text: "My text", baseline: .string("Old text"))
        draft.sync(for: key)
        let keptOther = draft.keepMine(against: .string("Other text"), for: key)
        #expect(keptOther)
        #expect(OCUnsent.value(key, as: OCEntryDraft.self) == OCEntryDraft(text: "My text", baseline: .string("Other text")))
    }

    @Test func anotherDevicesChangeRightAfterSavingKeepsTheDraftAndConflictOnRefresh() {
        let key = OCEntryDraft.Key(server: UUID(), sessionID: "ses_fixture")
        defer { OCUnsent.keep(nil as OCEntryDraft?, for: key) }

        var draft = OCEntryDraft(text: "My text", baseline: .string("Old text"))
        let clean = draft.saved(readBack: .string("My text"), for: key)
        #expect(clean && OCUnsent.value(key, as: OCEntryDraft.self) == nil)

        draft = OCEntryDraft(text: "My text", baseline: .string("Old text"))
        let remote: OCValue = "Other text"
        let kept = draft.saved(readBack: remote, for: key)
        #expect(!kept && draft.text == "My text")
        #expect(draft.baseline == "Old text")
        #expect(OCUnsent.value(key, as: OCEntryDraft.self) == draft)
        #expect(OCEntryRefresh(preserveDraft: draft.hasUnsavedChanges, baseline: draft.baseline, remote: remote)
                == .conflict(remote))
    }

    @Test func refreshKeepsAReadBackConflictEvenIfTheServerStillHasTheOriginal() {
        let baseline: OCValue = "Old text"
        #expect(OCEntryRefresh(preserveDraft: true, baseline: baseline, remote: baseline, matchesConflict: true)
                == .conflict(baseline))
    }

    @Test func discardingAfterASaveConflictUsesTheServerVersion() {
        let key = OCEntryDraft.Key(server: UUID(), sessionID: "ses_fixture")
        defer { OCUnsent.keep(nil as OCEntryDraft?, for: key) }

        let readBacks: [OCValue?] = ["Other text", nil]
        for remote in readBacks {
            var draft = OCEntryDraft(text: "My text", baseline: "Old text")
            let confirmed = draft.saved(readBack: remote, for: key)
            #expect(!confirmed)

            draft.discard(conflictingRemote: .some(remote), for: key)
            #expect(draft.baseline == remote)
            #expect(draft.text == (remote?.string ?? ""))
            #expect(!draft.hasUnsavedChanges)
            #expect(OCUnsent.value(key, as: OCEntryDraft.self) == nil)
        }
    }

    private func fixture(parent: String? = nil, held: Bool = false) throws -> OCAPI {
        EntryProtocol.state.withLock { $0 = .init(parent: parent, holdOwnership: held) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EntryProtocol.self]
        let transport = URLSession(configuration: config)
        let baseURL = try #require(URL(string: "https://fixture.invalid"))
        return try OCAPI(baseURL: baseURL, token: "fixture-only", transport: transport)
    }

    private func waitForOwnershipRead() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while EntryProtocol.gate.withLock({ $0 == nil }) {
            if clock.now >= deadline { throw OCError("Timed out waiting for the synthetic ownership read.") }
            try await clock.sleep(for: .milliseconds(10))
        }
    }

    private final class ScopeProbe {
        var active: UUID
        init(active: UUID) { self.active = active }
    }
}

private final class EntryProtocol: URLProtocol {
    struct State: Sendable {
        var parent: String?
        var holdOwnership: Bool
        var trace: [String] = []
        var entry: String?
    }

    struct HeldResponse: @unchecked Sendable {
        let source: EntryProtocol
        let body: OCValue
        let url: URL

        func release() { source.respond(url, status: 200, body: body) }
    }

    static let state = Mutex(State(parent: nil, holdOwnership: false))
    static let gate = Mutex<HeldResponse?>(nil)

    static func release() {
        let response = gate.withLock { gate in
            let retained = gate
            gate = nil
            return retained
        }
        response?.release()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "fixture.invalid", let method = request.httpMethod,
              request.value(forHTTPHeaderField: "Authorization") != nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let settings = Self.state.withLock { state in
            state.trace.append(method + " " + url.path)
            return (state.parent, state.holdOwnership, state.entry)
        }
        if method == "GET" && url.path == "/api/session/ses_fixture" {
            var session: [String: OCValue] = ["id": "ses_fixture", "title": "Synthetic"]
            session["parentID"] = settings.0.map(OCValue.string)
            let body: OCValue = ["data": .object(session)]
            if settings.1 {
                Self.gate.withLock { $0 = HeldResponse(source: self, body: body, url: url) }
            } else {
                respond(url, status: 200, body: body)
            }
        } else if method == "GET", url.path.hasSuffix("/instructions/entries"), let entry = settings.2 {
            respond(url, status: 200, body: ["data": [["key": .string(OCCoordinatorEntries.key), "value": .string(entry)]]])
        } else if method == "PUT" || method == "DELETE" {
            respond(url, status: 204)
        } else {
            respond(url, status: 404)
        }
    }

    private func respond(_ url: URL, status: Int, body: OCValue? = nil) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let body, let data = try? JSONEncoder().encode(body) { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private let entryFixtureKey = "OC_DIRECT_ENTRY_FIXTURE"

private struct EntryStockFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[entryFixtureKey] != nil))
@MainActor
func editingStockCoordinatorEntriesRequiresAnExactMainSession() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[entryFixtureKey])
    let fixture = try JSONDecoder().decode(EntryStockFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    guard (1...65535).contains(fixture.port), let url = URL(string: "http://127.0.0.1:\(fixture.port)") else {
        throw OCError("The isolated coordinator fixture address is unavailable.")
    }
    let api = try await OCAPI(baseURL: url, token: OCAPI.redeem(fixture.pairingCode, at: url))
    #expect(try await api.get("/api/info")["version"] == "2.6.6")
    let sessions = OCSessionClient(api: api)
    let root = try await sessions.create(directory: fixture.directory, title: "Synthetic root")
    let created = try await api.send("POST", "/api/session", body: [
        "parentID": .string(root.id), "location": ["directory": .string(fixture.directory)], "title": "Synthetic child"
    ])
    let childID = try #require(created["data"]["id"].string)
    let child = try await sessions.session(childID)
    #expect(child.parentID == root.id)

    let rootEntries = OCCoordinatorEntries(api: api, sessionID: root.id, isCurrent: { true })
    let childEntries = OCCoordinatorEntries(api: api, sessionID: child.id, isCurrent: { true })
    let childBefore = try await childEntries.entries()
    try await rootEntries.put("Synthetic guidance")
    let rootAfter = try await rootEntries.entries()
    #expect(rootAfter.contains { $0.key == OCCoordinatorEntries.key && $0.value == "Synthetic guidance" })
    await #expect(throws: OCError.self) { try await childEntries.put("Should remain absent") }
    await #expect(throws: OCError.self) { try await childEntries.remove() }
    #expect(try await childEntries.entries() == childBefore)
    #expect(try await rootEntries.entries() == rootAfter)
    try await rootEntries.remove()
    #expect(try await rootEntries.entries().allSatisfy { $0.key != OCCoordinatorEntries.key })
}
