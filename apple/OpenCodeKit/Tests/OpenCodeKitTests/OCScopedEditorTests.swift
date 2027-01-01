import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor @Suite(.serialized)
struct OCScopedEditorTests {
    @Test func folderScopeStartsEmptyAndCancelledRefreshUnlocksTheCurrentFolder() async throws {
        let api = try fixture()
        defer { Fixture.release() }
        let nextAPI = try makeAPI("second")
        let first = OCFolderListing(api: api, directory: "/first")
        let second = OCFolderListing(api: nextAPI, directory: "/second")
        let firstScope = OCFileScope(server: api.scopeID, directory: "/first", sessionID: nil)
        #expect(firstScope != OCFileScope(server: api.scopeID, directory: "/second", sessionID: nil))
        #expect(firstScope != OCFileScope(server: nextAPI.scopeID, directory: "/first", sessionID: nil))
        await first.load(force: false)
        #expect(first.entries.map(\.name) == ["first.txt"])
        Fixture.state.withLock { $0.hold = .folder("/second"); $0.folderError = "/second" }
        let opening = Task { await second.load(force: false) }
        try await waitForHeldResponse()
        #expect(second.loading && second.entries.isEmpty)
        Fixture.release()
        await opening.value
        #expect(second.entries.isEmpty && second.issue != nil)
        #expect(first.entries.map(\.name) == ["first.txt"])

        Fixture.state.withLock { $0.hold = .folder("/first") }
        let refreshing = Task { await first.load(force: true) }
        try await waitForHeldResponse()
        refreshing.cancel()
        await refreshing.value
        Fixture.release()
        #expect(!first.loading && first.issue == nil)
        #expect(first.entries.map(\.name) == ["first.txt"])
        await first.load(force: true)
        #expect(Fixture.state.withLock { $0.folders } == ["/first", "/second", "/first", "/first"])
    }

    @Test func anEmptySubfolderCanRefreshWhenAFileAppears() async throws {
        let api = try fixture()
        Fixture.state.withLock { $0.emptyFolder = true }
        let listing = OCFolderListing(api: api, directory: "/first", folderPath: "notes")
        #expect(!listing.canRefreshEmptyFolder)

        await listing.load(force: true)
        #expect(listing.canRefreshEmptyFolder)

        Fixture.state.withLock { $0.emptyFolder = false }
        await listing.load(force: true, revision: 1)
        #expect(listing.entries.map(\.path) == ["notes/first.txt"])
        #expect(!listing.canRefreshEmptyFolder)
    }

    @Test func delayedGuidanceSaveCannotBecomeTheNextProjectsBaseline() async throws {
        let api = try fixture()
        defer { Fixture.release() }
        let nextAPI = try makeAPI("second")
        let original = OCGuidanceDocument(api: api, project: "/first")
        let replacement = OCGuidanceDocument(api: nextAPI, project: "/second")
        await original.load()
        original.text = "First revision"
        Fixture.state.withLock { $0.hold = .write("/first") }
        let saving = Task { await original.save() }
        try await waitForHeldResponse()
        #expect(original.saving)
        await replacement.load()
        #expect(replacement.file?.directory == "/second" && replacement.text == "Second original")
        replacement.text = "Second revision"
        await replacement.save()
        Fixture.release()
        await saving.value
        #expect(!replacement.saving && replacement.issue == nil && replacement.saved)
        #expect(replacement.file?.directory == "/second" && replacement.text == "Second revision")
        #expect(original.file?.directory == "/first")
        let committed = Fixture.state.withLock { state in
            (state.writes, state.files)
        }
        #expect(committed.0 == ["/first", "/second"])
        #expect(committed.1["/first"] == Data("First revision".utf8))
        #expect(committed.1["/second"] == Data("Second revision".utf8))
    }

    @Test func cancelledGuidanceLoadDoesNotLeaveAnErrorOrPreventTheNextLoad() async throws {
        let api = try fixture()
        defer { Fixture.release() }
        let document = OCGuidanceDocument(api: api, project: "/first")
        Fixture.state.withLock { $0.hold = .read("/first") }
        let opening = Task { await document.load() }
        try await waitForHeldResponse()
        opening.cancel()
        await opening.value
        Fixture.release()
        #expect(document.file == nil && document.issue == nil && !document.loading)
        await document.load()
        #expect(document.file?.directory == "/first" && document.issue == nil)
    }

    @Test func returningToTheSameGoalEditorKeepsDraftAndInFlightCommand() async throws {
        let api = try fixture()
        defer { Fixture.release() }
        let editor = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await editor.refresh()
        editor.editDraft("Unsubmitted objective")
        Fixture.state.withLock { $0.goal = Self.goal("new_remote", "Updated server objective") }
        await editor.refresh()
        #expect(editor.goal?.objective == "Updated server objective")
        #expect(editor.draft == "Unsubmitted objective")

        Fixture.state.withLock { $0.hold = .command }
        let command = Task { await editor.start() }
        try await waitForHeldResponse()
        await editor.refresh()
        await editor.start()
        #expect(editor.busy == .writing && editor.draft == "Unsubmitted objective")
        #expect(Fixture.state.withLock { $0.goalReads == 2 && $0.goalWrites == 1 })
        Fixture.release()
        await command.value
        #expect(editor.busy == nil && editor.goal?.objective == "Unsubmitted objective")
        #expect(Fixture.state.withLock { $0.goalReads == 3 && $0.goalWrites == 1 })
    }

    @Test func refreshIsAvailableAfterSuccessAndReadsThePausedGoal() async throws {
        let api = try fixture()
        let editor = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        #expect(!editor.showsRefresh)
        await editor.refresh()
        #expect(editor.goal?.status == .active && editor.errorMessage == nil)
        #expect(editor.showsRefresh)

        editor.editDraft("My replacement")
        defer { editor.discardDraft() }
        Fixture.state.withLock { $0.goal["status"] = "paused" }
        await editor.refresh()
        #expect(editor.goal?.status == .paused)
        #expect(editor.draft == "My replacement")
        #expect(editor.showsRefresh)
    }

    @Test func refreshingAnActiveGoalKeepsAClearedEditorUntilItReopens() async throws {
        let api = try fixture()
        let editor = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await editor.refresh()
        editor.editDraft("")
        Fixture.state.withLock { $0.goal["status"] = "complete" }
        await editor.refresh()
        #expect(editor.goal?.status == .complete && editor.draft.isEmpty && editor.hasLocalDraft && !editor.hasUnsentDraft)
        let reopened = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await reopened.refresh()
        #expect(reopened.draft == reopened.goal?.objective && !reopened.draft.isEmpty)
    }

    @Test func typingTheOriginalGoalLetsTheNextRefreshReplaceIt() async throws {
        let api = try fixture()
        let editor = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await editor.refresh()
        let original = try #require(editor.goal?.objective)
        editor.editDraft("My replacement")
        #expect(editor.hasUnsentDraft)
        editor.editDraft(original)
        #expect(!editor.hasUnsentDraft)

        Fixture.state.withLock { $0.goal = Self.goal("new_remote", "Updated server objective") }
        await editor.refresh()
        #expect(editor.goal?.objective == "Updated server objective")
        #expect(editor.draft == "Updated server objective" && !editor.canSubmit)
    }

    @Test func closingTheInstructionsPageKeepsUnsavedTextAndNoticesANewerFile() async throws {
        let api = try fixture()
        let first = OCGuidanceDocument(api: api, project: "/first")
        await first.load()
        first.text = "Typed but not saved"

        let reopened = OCGuidanceDocument(api: api, project: "/first")
        await reopened.load()
        #expect(reopened.text == "Typed but not saved" && reopened.canSave && !reopened.changedOnServer)
        // Another project, or another server, never sees it.
        let other = OCGuidanceDocument(api: api, project: "/second")
        await other.load()
        #expect(other.text == "Second original" && !other.edited)
        let server = OCGuidanceDocument(api: try makeAPI("second"), project: "/first")
        await server.load()
        #expect(server.text == "First original")

        Fixture.state.withLock { $0.files["/first"] = Data("Changed elsewhere".utf8) }
        for _ in 0..<2 {
            let conflicted = OCGuidanceDocument(api: api, project: "/first")
            await conflicted.load()
            #expect(conflicted.text == "Typed but not saved" && conflicted.changedOnServer)
            conflicted.text += "."
            conflicted.text.removeLast()
        }
        let last = OCGuidanceDocument(api: api, project: "/first")
        await last.load()
        last.discard()
        #expect(last.text == "Changed elsewhere" && !last.edited && !last.changedOnServer)
        let clean = OCGuidanceDocument(api: api, project: "/first")
        await clean.load()
        #expect(clean.text == "Changed elsewhere" && !clean.edited)
    }

    @Test func inFlightGuidanceSaveDoesNotEraseNewerReopenedDraft() async throws {
        let api = try fixture()
        defer { Fixture.release() }
        let first = OCGuidanceDocument(api: api, project: "/first")
        await first.load()
        first.text = "Version A"

        // Hold the pre-write read inside file.write so the reopened editor starts before Version A lands.
        Fixture.state.withLock { $0.hold = .read("/first") }
        let saving = Task { await first.save() }
        try await waitForHeldResponse()

        let reopened = OCGuidanceDocument(api: api, project: "/first")
        await reopened.load()
        #expect(reopened.text == "Version A")
        reopened.text = "Version B"

        Fixture.release()
        await saving.value

        let after = OCGuidanceDocument(api: api, project: "/first")
        await after.load()
        #expect(after.text == "Version B" && after.edited && after.changedOnServer)
        after.discard()
    }

    @Test func loadingInstructionsMatchingTheDraftClearsTheStaleDraftAndBaseline() async throws {
        let api = try fixture()
        let first = OCGuidanceDocument(api: api, project: "/first")
        await first.load()
        first.text = "Version 2"

        Fixture.state.withLock { $0.files["/first"] = Data("Version 2".utf8) }
        let matching = OCGuidanceDocument(api: api, project: "/first")
        await matching.load()
        #expect(matching.text == "Version 2" && !matching.edited && !matching.changedOnServer)

        matching.text = "Version 2 edited"
        #expect(matching.edited && !matching.changedOnServer)
        matching.discard()

        matching.text = "Version 2 again"
        Fixture.state.withLock { $0.files["/first"] = Data("Version 2 again".utf8) }
        let reopened = OCGuidanceDocument(api: api, project: "/first")
        await reopened.load()
        #expect(reopened.text == "Version 2 again" && !reopened.edited)

        Fixture.state.withLock { $0.files["/first"] = Data("Version 3".utf8) }
        let latest = OCGuidanceDocument(api: api, project: "/first")
        await latest.load()
        #expect(latest.text == "Version 3" && !latest.edited && !latest.changedOnServer)
    }

    @Test func instructionsStartedBeforeTheFileExistedNoticeOneMadeElsewhere() async throws {
        let api = try fixture()
        Fixture.state.withLock { $0.files["/first"] = nil }
        let first = OCGuidanceDocument(api: api, project: "/first")
        await first.load()
        first.text = "Typed but not saved"

        Fixture.state.withLock { $0.files["/first"] = Data("Made elsewhere".utf8) }
        let reopened = OCGuidanceDocument(api: api, project: "/first")
        await reopened.load()
        #expect(reopened.text == "Typed but not saved" && reopened.changedOnServer)
        reopened.discard()
    }

    @Test func closingTheGoalPageKeepsTheTypedGoalUntilItStarts() async throws {
        let api = try fixture()
        let editor = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await editor.refresh()
        editor.editDraft("Typed but not started")
        let reopened = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await reopened.refresh()
        #expect(reopened.draft == "Typed but not started")
        #expect(OCGoalEditorState(api: api, sessionID: "ses_other", directory: "/first").draft.isEmpty)
        await reopened.start()
        #expect(reopened.goal?.objective == "Typed but not started")
        #expect(OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first").draft.isEmpty)
    }

    @Test(arguments: ["Different objective", " Submitted objective"])
    func finishingAGoalStartKeepsANewerDraft(replacement: String) async throws {
        let api = try fixture()
        defer { Fixture.release() }
        let first = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await first.refresh()
        first.editDraft(" Submitted objective")

        Fixture.state.withLock { $0.hold = .command }
        let starting = Task { await first.start() }
        try await waitForHeldResponse()

        let reopened = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await reopened.refresh()
        reopened.editDraft(replacement)

        Fixture.release()
        await starting.value
        #expect(first.goal?.objective == "Submitted objective" && first.errorMessage == nil)

        let after = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await after.refresh()
        #expect(after.draft == replacement && after.hasUnsentDraft)
        after.discardDraft()
    }

    @Test func clearingTheCurrentGoalKeepsTheUnsentReplacement() async throws {
        let api = try fixture()
        let editor = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await editor.refresh()
        editor.editDraft("Replacement objective")

        await editor.apply(.clear)
        #expect(editor.goal == nil && editor.noticeMessage == "Goal cleared.")
        #expect(editor.draft == "Replacement objective" && editor.canSubmit)

        let reopened = OCGoalEditorState(api: api, sessionID: "ses_fixture", directory: "/first")
        await reopened.refresh()
        #expect(reopened.draft == "Replacement objective" && reopened.canSubmit)
        reopened.discardDraft()
    }

    @Test func refreshingCoordinatorAfterRemoteRevertPreservesTheDraftAndClearsConflict() {
        let baseline: OCValue = "Saved guidance"
        #expect(OCEntryRefresh(preserveDraft: true, baseline: baseline, remote: "Changed on server")
                == .conflict("Changed on server"))
        #expect(OCEntryRefresh(preserveDraft: true, baseline: baseline, remote: baseline) == .preserveDraft)
        #expect(OCEntryRefresh(preserveDraft: false, baseline: baseline, remote: "Changed on server") == .replaceDraft)
    }

    @Test func attachmentTextPreviewAcceptsEmptyFilesAndAnInterruptedUnicodeScalar() throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(component: "fixture.txt")
        let limit = 256 * 1_024
        try Data().write(to: file)
        let empty = try #require(try OCUTF8Preview.read(file, limit: limit))
        #expect(empty.text.isEmpty && !empty.truncated)
        var body = Data(repeating: 65, count: limit - 2)
        body.append(Data("🙂 and the rest".utf8))
        try body.write(to: file)
        let prefix = try #require(try OCUTF8Preview.read(file, limit: limit))
        #expect(prefix.truncated && prefix.text.utf8.count == limit - 2)
        #expect(OCUTF8Preview.decode(Data([0xFF]), limit: limit) == nil)
    }

    fileprivate static func goal(_ id: String, _ text: String) -> OCValue {
        ["id": .string(id), "objective": .string(text), "status": "active"]
    }

    private func fixture() throws -> OCAPI {
        Fixture.state.withLock { $0 = .init(goal: Self.goal("initial", "Original objective")) }
        return try makeAPI("first")
    }

    private func makeAPI(_ server: String) throws -> OCAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Fixture.self]
        let address = try #require(URL(string: "https://\(server).invalid"))
        return try OCAPI(baseURL: address, token: "fixture-only", transport: URLSession(configuration: config))
    }

    private func waitForHeldResponse() async throws {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(3))
        while Fixture.gate.withLock({ $0 == nil }) {
            if clock.now >= end { throw OCError("Timed out waiting for a synthetic request.") }
            try await clock.sleep(for: .milliseconds(10))
        }
    }
}

private final class Fixture: URLProtocol {
    enum Operation: Equatable, Sendable { case folder(String), read(String), write(String), command }

    struct State: Sendable {
        var goal: OCValue
        var files = ["/first": Data("First original".utf8), "/second": Data("Second original".utf8)]
        var writes: [String] = []
        var folders: [String] = []
        var hold: Operation?
        var folderError: String?
        var emptyFolder = false
        var goalReads = 0
        var goalWrites = 0
    }

    struct Held: @unchecked Sendable {
        let source: Fixture
        let url: URL
        let status: Int
        let bytes: Data
        func release() { source.respond(url, status: status, body: bytes) }
    }

    private let cancelled = Mutex(false)
    static let state = Mutex(State(goal: .null))
    static let gate = Mutex<Held?>(nil)

    static func release() {
        let held = gate.withLock { value in
            let held = value
            value = nil
            return held
        }
        held?.release()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { cancelled.withLock { $0 = true } }

    override func startLoading() {
        guard let url = request.url, url.host?.hasSuffix(".invalid") == true, let method = request.httpMethod,
              request.value(forHTTPHeaderField: "Authorization") != nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let scope = query.first { $0.name == "location[directory]" }?.value ?? ""
        let body = body()
        let response = Self.state.withLock { state -> (Int, Data, Bool) in
            var operation: Operation?
            var status = 200
            var result = Data()
            switch (method, url.path) {
            case ("GET", "/api/fs/list"):
                operation = .folder(scope)
                state.folders.append(scope)
                if state.folderError == scope { status = 503 }
                else if state.emptyFolder { result = Self.json(["data": []]) }
                else {
                    let folder = query.first { $0.name == "path" }?.value
                    let path = (folder.map { $0 + "/" } ?? "") + String(scope.dropFirst()) + ".txt"
                    result = Self.json(["data": [["path": .string(path), "type": "file"]]])
                }
            case ("GET", "/api/fs/read/AGENTS.md"):
                operation = .read(scope)
                if let file = state.files[scope] { result = file }
                else { status = 404 }
            case ("POST", "/api/experimental/fs/write"):
                operation = .write(scope)
                guard let body, query.contains(where: { $0.name == "path" && $0.value == "AGENTS.md" }) else {
                    return (400, Data(), false)
                }
                state.writes.append(scope)
                state.files[scope] = body
                status = 204
            case ("POST", "/api/rpc/opencode.goal/get"):
                state.goalReads += 1
                result = Self.json(["output": state.goal])
            case ("POST", "/api/session/ses_fixture/command"):
                operation = .command
                state.goalWrites += 1
                guard let body, let payload = try? JSONDecoder().decode(OCValue.self, from: body),
                      payload["name"] == "goal", let objective = payload["text"].string else {
                    return (400, Data(), false)
                }
                state.goal = objective == "clear" ? .null : ["id": "new_goal", "objective": .string(objective), "status": "active"]
                status = 204
            default:
                status = 404
            }
            let hold = operation != nil && state.hold == operation
            if hold { state.hold = nil }
            return (status, result, hold)
        }
        if response.2 {
            Self.gate.withLock { $0 = Held(source: self, url: url, status: response.0, bytes: response.1) }
        } else {
            respond(url, status: response.0, body: response.1)
        }
    }

    private static func json(_ value: OCValue) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }

    private func respond(_ url: URL, status: Int, body: Data) {
        guard !cancelled.withLock({ $0 }) else { return }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            result.append(contentsOf: buffer.prefix(read))
        }
        return result
    }
}

private let scopedFixtureKey = "OC_DIRECT_SCOPED_FIXTURE"

private struct StockScopedFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
    let siblingDirectory: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[scopedFixtureKey] != nil))
@MainActor
func scopedEditorsUseStockFilesAndGoals() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[scopedFixtureKey])
    let fixture = try JSONDecoder().decode(StockScopedFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    guard (1...65535).contains(fixture.port), let origin = URL(string: "http://127.0.0.1:\(fixture.port)") else {
        throw OCError("The isolated settings fixture address was invalid.")
    }
    let token = try await OCAPI.redeem(fixture.pairingCode, at: origin)
    let api = try OCAPI(baseURL: origin, token: token)
    #expect(try await api.get("/api/info")["version"] == "2.6.6")
    let guide = OCGuidanceDocument(api: api, project: fixture.directory)
    let sibling = OCGuidanceDocument(api: api, project: fixture.siblingDirectory)
    await guide.load()
    await sibling.load()
    #expect(guide.file?.original == nil && sibling.file?.original == nil)
    #expect(!guide.canSave)
    guide.text = "# Synthetic instructions\n\nKeep the fixture private.\n"
    await guide.save()
    #expect(guide.saved && guide.issue == nil && guide.file?.directory == fixture.directory)
    let siblingReadback = OCGuidanceDocument(api: api, project: fixture.siblingDirectory)
    await siblingReadback.load()
    #expect(siblingReadback.file?.original == nil)
    let files = OCFolderListing(api: api, directory: fixture.directory)
    await files.load(force: false)
    #expect(files.entries.contains { $0.name == "AGENTS.md" })

    let client = OCSessionClient(api: api)
    let created = try await client.create(directory: fixture.directory, title: "Synthetic goal")
    let goal = OCGoalEditorState(api: api, sessionID: created.id, directory: fixture.directory)
    await goal.refresh()
    #expect(goal.loaded && goal.goal == nil)
    goal.editDraft("Review the synthetic fixture")
    await goal.refresh()
    #expect(goal.draft == "Review the synthetic fixture")
    await goal.start()
    #expect(goal.goal?.objective == "Review the synthetic fixture")
}
