import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Test func projectModelLabelUsesStockSessionReference() throws {
    let native = try OCSession(raw: ["id": "ses_project", "model": ["providerID": "omlx", "id": "actual", "variant": "medium"]])
    #expect(native.modelLabel == "actual · oMLX")
    let unrelated = try OCSession(raw: ["id": "ses_project", "model": ["providerID": "omlx", "modelID": "earlier"]])
    #expect(unrelated.modelLabel == nil)
    let unavailable = try OCSession(raw: ["id": "ses_project", "model": ["providerID": "omlx"]])
    #expect(unavailable.modelLabel == nil)
}

@Test func contextSummaryUsesMeasuredTokensWhenTheNewLimitIsUnknown() throws {
    func context(limit: Int) throws -> ContextUsage {
        try #require(ContextUsage(sessionID: "ses_project", data: [
            "sessionID": "ses_project", "window": ["measured": 224, "limit": .number(Decimal(limit))],
            "steps": [], "buckets": []
        ]))
    }
    let known = try context(limit: 448)
    let unknown = try context(limit: 0)
    #expect(known.summary == 0.5.formatted(.percent.precision(.fractionLength(0))))
    #expect(unknown.summary == "\(224.formatted()) tokens")
}

@Test func refreshedDiffRejectsOldLinesEvenWhenTheFileIdentityStaysTheSame() throws {
    let before = try #require(try OCDiffEngine.parse(["data": [[
        "file": "fixture.txt", "status": "modified", "additions": 1, "deletions": 1,
        "patch": "@@ -1 +1 @@\n-original\n+first\n"
    ]]]).first)
    let after = try #require(try OCDiffEngine.parse(["data": [[
        "file": "fixture.txt", "status": "modified", "additions": 2, "deletions": 1,
        "patch": "@@ -1 +1,2 @@\n-original\n+second\n+third\n"
    ]]]).first)
    #expect(before.id == after.id && before != after)
    let oldLines = OCDiffEngine.lines(for: before)
    let newLines = OCDiffEngine.lines(for: after)
    var cache = OCDiffLineCache()
    cache.store(oldLines, for: before, current: [before])
    #expect(cache.lines(for: before) == oldLines)
    #expect(cache.lines(for: after) == nil)

    cache.retain([after])
    cache.store(oldLines, for: before, current: [after])
    #expect(cache.lines(for: before) == nil)
    #expect(cache.lines(for: after) == nil)
    cache.store(newLines, for: after, current: [after])
    cache.store(oldLines, for: before, current: [after])
    #expect(cache.lines(for: after)?.filter { $0.kind == .added }.map(\.text) == ["second", "third"])
}

@Test func unifiedDiffSkipsHeadersAndDoesNotCountMissingNewlineMarkers() {
    let patch = #"""
        Index: fixture.txt
        ===================================================================
        new file mode 100644
        --- fixture.txt
        +++ fixture.txt
        @@ -4,2 +8,2 @@
        -old
        \ No newline at end of file
        +new
         context
        """#
    let file = OCFileDiff(id: "fixture.txt", file: "fixture.txt", status: .modified,
                          additions: 1, deletions: 1, patch: patch)
    let lines = OCDiffEngine.lines(for: file)
    #expect(lines.map(\.kind) == [.hunk, .removed, .added, .context])
    #expect(lines.map(\.oldLine) == [nil, 4, nil, 5])
    #expect(lines.map(\.newLine) == [nil, nil, 8, 9])
    #expect(lines.last?.text == "context")
}

@Suite(.serialized) @MainActor
struct OCProjectUsageRefreshTests {
    @Test(arguments: [false, true])
    func olderUsageLoadCannotOverwriteLatestTotalsOrSurfaceAnError(oldFailure: Bool) async throws {
        UsageProtocol.state.withLock { $0 = .init(oldFailure: oldFailure) }
        defer { UsageProtocol.release() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UsageProtocol.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://usage-fixture.invalid")),
                            token: "fixture-only", transport: URLSession(configuration: config))
        let state = OCSessionUsageState(api: api, sessionID: "ses_project")
        let first = Task { await state.load() }
        defer { first.cancel() }
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(3))
        while UsageProtocol.held.withLock({ $0 == nil }) || UsageProtocol.state.withLock({ $0.sessionReads < 1 }) {
            if clock.now >= end { throw OCError("Timed out waiting for the synthetic usage refresh.") }
            try await clock.sleep(for: .milliseconds(10))
        }
        UsageProtocol.state.withLock { $0.newest = true }
        await state.load()
        #expect(state.usage?.used == 224 && state.usage?.contextLimit == 4_096)
        #expect(state.session?.raw["tokens"]["input"].int == 224)
        #expect(!state.loading && state.errorMessage == nil)
        UsageProtocol.release()
        await first.value
        #expect(state.usage?.used == 224 && state.usage?.contextLimit == 4_096)
        #expect(state.session?.raw["tokens"]["input"].int == 224)
        #expect(!state.loading && state.errorMessage == nil)
    }

    @Test func sessionReadFailureMarksRetainedTotalsUntilTheyRefresh() async throws {
        UsageProtocol.state.withLock { $0 = .init(oldFailure: false, holdOlderContext: false) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UsageProtocol.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://usage-fixture.invalid")),
                            token: "fixture-only", transport: URLSession(configuration: config))
        let state = OCSessionUsageState(api: api, sessionID: "ses_project")
        await state.load()
        #expect(state.usage?.used == 110 && state.session?.raw["tokens"]["input"].int == 110)
        #expect(!state.totalsAreStale)

        UsageProtocol.state.withLock {
            $0.newest = true
            $0.sessionFailure = true
        }
        await state.load()
        #expect(state.usage?.used == 224 && state.errorMessage == nil)
        #expect(state.session?.raw["tokens"]["input"].int == 110)
        #expect(state.totalsAreStale)

        UsageProtocol.state.withLock { $0.sessionFailure = false }
        await state.load()
        #expect(state.session?.raw["tokens"]["input"].int == 224)
        #expect(!state.totalsAreStale)
    }
}

private final class UsageProtocol: URLProtocol {
    struct State: Sendable {
        let oldFailure: Bool
        var holdOlderContext = true
        var newest = false
        var sessionReads = 0
        var sessionFailure = false
    }
    struct HeldResponse: @unchecked Sendable {
        let source: UsageProtocol
        let url: URL
        let status: Int
        let value: OCValue
        func release() { source.reply(url, status: status, value: value) }
    }
    static let state = Mutex(State(oldFailure: false))
    static let held = Mutex<HeldResponse?>(nil)

    static func release() {
        let response = held.withLock { value in
            let response = value
            value = nil
            return response
        }
        response?.release()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "usage-fixture.invalid", request.httpMethod == "GET",
              request.value(forHTTPHeaderField: "Authorization") != nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let snap = Self.state.withLock { state in
            if url.path == "/api/session/ses_project" { state.sessionReads += 1 }
            return state
        }
        let measured = OCValue.number(Decimal(snap.newest ? 224 : 110))
        if url.path == "/api/session/ses_project" {
            if snap.sessionFailure { reply(url, status: 503, value: [:]); return }
            reply(url, status: 200, value: ["data": [
                "id": "ses_project", "model": ["providerID": "omlx", "id": "actual"], "tokens": ["input": measured]
            ]])
        } else if url.path == "/api/experimental/session/ses_project/context/usage",
                  url.query == "includeText=false" {
            let payload: OCValue = ["data": [
                "sessionID": "ses_project", "window": ["measured": measured, "limit": 4_096],
                "estimatedTotal": 12, "buckets": [["id": "chat", "tokens": 40, "count": 1]], "steps": []
            ]]
            if snap.newest || !snap.holdOlderContext { reply(url, status: 200, value: payload) }
            else {
                Self.held.withLock { $0 = HeldResponse(source: self, url: url, status: snap.oldFailure ? 503 : 200, value: payload) }
            }
        } else {
            reply(url, status: 404, value: [:])
        }
    }

    private func reply(_ url: URL, status: Int, value: OCValue) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil),
              let bytes = try? JSONEncoder().encode(value) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private let stockProjectFixtureKey = "OC_DIRECT_PROJECT_FIXTURE"

private struct StockProjectFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[stockProjectFixtureKey] != nil))
@MainActor
func projectUsageReadsTheActualStockModelAndWindow() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[stockProjectFixtureKey])
    let fixture = try JSONDecoder().decode(StockProjectFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    guard (1...65535).contains(fixture.port), let origin = URL(string: "http://127.0.0.1:\(fixture.port)") else {
        throw OCError("Invalid synthetic project fixture address.")
    }
    let api = try await OCAPI(baseURL: origin, token: OCAPI.redeem(fixture.pairingCode, at: origin))
    #expect(try await api.get("/api/info")["version"] == "2.6.6")
    let client = OCSessionClient(api: api)
    let model = OCModelReference(providerID: "omlx", modelID: "first")
    let parent = try await client.create(directory: fixture.directory, model: model.native)
    let child = try await api.send("POST", "/api/session", body: ["parentID": .string(parent.id), "model": model.native])
    let childID = try #require(child["data"]["id"].string)
    let entered = try await client.session(childID)
    #expect(entered.parentID == parent.id && entered.modelLabel == "first · oMLX")
    try await client.send(parent.id, messageID: OCSessionClient.newMessageID(), text: "Measure the synthetic conversation.")
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(10))
    while try await !client.history(parent.id).rows.contains(where: { $0.type == "assistant" && $0.finish == "stop" }) {
        if clock.now >= deadline { throw OCError("The synthetic assistant reply did not finish.") }
        try await clock.sleep(for: .milliseconds(45))
    }
    let usage = OCSessionUsageState(api: api, sessionID: parent.id)
    await usage.load()
    #expect(usage.session?.modelLabel == entered.modelLabel)
    #expect(usage.usage?.contextLimit == 65_536)
    #expect((usage.usage?.used ?? 0) > 0)
    #expect(usage.errorMessage == nil)
}

@Test func aLongFileCanBeShownInFull() {
    let patch = "@@ -0,0 +1,700 @@\n" + (1...700).map { "+line \($0)" }.joined(separator: "\n")
    let file = OCFileDiff(id: "long.txt", file: "long.txt", status: .added, additions: 700, deletions: 0, patch: patch)
    let short = OCDiffEngine.lines(for: file)
    #expect(short.count == OCDiffEngine.maxLines + 1 && short.last?.kind == .hunk)
    let full = OCDiffEngine.lines(for: file, limit: .max)
    #expect(full.count == 701 && full.last?.text == "line 700")
    var cache = OCDiffLineCache()
    cache.store(short, for: file, current: [file])
    cache.forget(file)
    #expect(cache.lines(for: file) == nil)
}

@Test @MainActor func truncatedDiffOffersToShowTheFullDiff() {
    let limit = OCDiffEngine.maxLines
    #expect(OCSessionChanges.fullDiffTitle(lineCount: limit + 1, showingFullDiff: false) == "Show full diff")
    #expect(OCSessionChanges.fullDiffTitle(lineCount: limit, showingFullDiff: false) == nil)
    #expect(OCSessionChanges.fullDiffTitle(lineCount: limit + 1, showingFullDiff: true) == nil)
}
