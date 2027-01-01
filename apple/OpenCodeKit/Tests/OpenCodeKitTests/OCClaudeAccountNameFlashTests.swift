import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit
#if os(macOS)
import AppKit
import SwiftUI
#endif

@Test func modelSettingsDisplayCopyKeepsSavedClaudeAccountNames() throws {
    let config: OCValue = [
        "providers": ["claude-agent": ["settings": ["unboundAccountNames": ["claude-1": "Harbor"]]]],
    ]
    let option = try #require(OCModelOption(native: [
        "providerID": "claude-agent", "id": "opus", "name": "Opus (Harbor)", "enabled": true,
    ]))
    let catalog = OCModelCatalog(models: [option], agents: [], nativeDefault: OCModelDefault(native: option.reference.native))
    let prefs = OCModelPreferences(
        file: .init(directory: "/fixture", name: "opencode.jsonc", original: try JSONEncoder().encode(config)),
        configured: config, global: catalog, channelDefault: catalog.nativeDefault
    )
    let bytes = try JSONEncoder().encode(OCModelPreferencesCopy(prefs))
    let restored = try JSONDecoder().decode(OCModelPreferencesCopy.self, from: bytes).display
    #expect(OCClaudeAccountNames(restored.configured).name(for: "claude-1") == "Harbor")
}

@Test func unknownAccountNamesDrawNothingInsteadOfTheFallbackName() throws {
    let limits = try #require(OCUsageLimits(["providers": [
        ["provider": "claude-agent", "name": "Claude", "accounts": [
            ["id": "claude-1", "ordinal": 1, "checkedAt": 1_798_054_190_000,
             "windows": [["id": "week", "percent": 10]]],
        ]],
    ]]))
    let unknown = limits.gauges(accountNames: nil, namesKnown: false)
    #expect(unknown.map(\.name) == [""])
    #expect(!unknown[0].spoken(now: Date(timeIntervalSince1970: 1_798_054_190)).hasPrefix(","))
    let noCustomName = OCClaudeAccountNames([
        "providers": ["claude-agent": ["settings": ["unboundAccountNames": OCValue.object([:])]]],
    ])
    #expect(try #require(limits.claudeAccounts.first).label(using: noCustomName) == "Account 1")
    // A caller with no names to offer keeps the standard label.
    #expect(try #require(limits.claudeAccounts.first).label(using: nil) == "Account 1")
    let saved = OCClaudeAccountNames([
        "providers": ["claude-agent": ["settings": ["unboundAccountNames": ["claude-1": "Harbor"]]]],
    ])
    #expect(try #require(limits.claudeAccounts.first).label(using: saved) == "Harbor")
}

private struct FlashCopyValue: OCSettingsDisplaySnapshot, Equatable { let value: String }

@Test func removingOneSurfaceKeepsOtherDisplayCopies() async throws {
    let root = FileManager.default.temporaryDirectory.appending(component: "flash-copies-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = OCSettingsDisplayCopies(directory: root)
    let picker = OCSettingsDisplayCopies.Key(server: "server", pairing: "pairing", surface: "model-picker", directory: "/a")
    let plans = OCSettingsDisplayCopies.Key(server: "server", pairing: "pairing", surface: "plans", directory: "/a")
    await cache.save(FlashCopyValue(value: "Old title"), for: picker)
    await cache.save(FlashCopyValue(value: "Kept"), for: plans)
    await cache.remove(surfaces: ["model-picker"], for: picker)
    #expect(await cache.load(FlashCopyValue.self, for: picker) == nil)
    #expect(await cache.load(FlashCopyValue.self, for: plans) == FlashCopyValue(value: "Kept"))
}

@MainActor @Test func settingsUsagePublishesMetersWhileTheNameReadIsHeldBack() async throws {
    let host = "held-\(UUID().uuidString.lowercased()).invalid"
    let api = try wireAPI(host, holdConfig: true, configOutcomes: [])
    defer { DelayedAccountNameWire.release(host); DelayedAccountNameWire.remove(host) }

    let facts = OCSettingsFacts()
    let task = Task { await facts.readUsage(api, directory: "/fixture/project") }
    let deadline = ContinuousClock.now + .seconds(4)
    while !DelayedAccountNameWire.readReached(host) && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(DelayedAccountNameWire.readReached(host))
    var published: OCSettingsFacts.Usage?
    while ContinuousClock.now < deadline {
        if let usage = facts.usage(in: "/fixture/project", server: api.scopeID) { published = usage; break }
        try await Task.sleep(for: .milliseconds(5))
    }
    let pending = try #require(published, "Meters must appear while the config read is still held back.")
    let pendingLimits = try #require(pending.limits)
    #expect(!pendingLimits.claudeAccounts.isEmpty)
    #expect(!pending.namesKnown)
    #expect(pendingLimits.gauges(accountNames: pending.accountNames, namesKnown: pending.namesKnown).map(\.name) == [""])

    DelayedAccountNameWire.release(host)
    _ = await task.value
    let loaded = try #require(facts.usage(in: "/fixture/project", server: api.scopeID))
    #expect(loaded.namesKnown)
    #expect(loaded.accountNames?.name(for: "claude-1") == "Harbor")
    #expect(loaded.limits?.gauges(accountNames: loaded.accountNames, namesKnown: loaded.namesKnown).map(\.name) == ["Harbor"])
}

@MainActor @Test func knownClaudeAccountNamesSurviveAFailedRead() async throws {
    let host = "kept-\(UUID().uuidString.lowercased()).invalid"
    let api = try wireAPI(host, holdConfig: false, configOutcomes: [true, false])
    defer { DelayedAccountNameWire.remove(host) }

    let facts = OCSettingsFacts()
    await facts.readUsage(api, directory: "/fixture/project")
    let first = try #require(facts.usage(in: "/fixture/project", server: api.scopeID))
    #expect(first.accountNames?.name(for: "claude-1") == "Harbor")

    await facts.readUsage(api, directory: "/fixture/project")
    let second = try #require(facts.usage(in: "/fixture/project", server: api.scopeID))
    #expect(second.namesKnown)
    #expect(second.accountNames?.name(for: "claude-1") == "Harbor")
    #expect(second.limits?.gauges(accountNames: second.accountNames, namesKnown: second.namesKnown).map(\.name) == ["Harbor"])
}

@MainActor @Test func neverReadClaudeAccountFailureShowsTheStandardLabel() async throws {
    let host = "failed-\(UUID().uuidString.lowercased()).invalid"
    let api = try wireAPI(host, holdConfig: false, configOutcomes: [false])
    defer { DelayedAccountNameWire.remove(host) }

    let facts = OCSettingsFacts()
    await facts.readUsage(api, directory: "/fixture/project")
    let usage = try #require(facts.usage(in: "/fixture/project", server: api.scopeID))
    #expect(usage.namesKnown)
    #expect(usage.accountNames == nil)
    #expect(usage.limits?.gauges(accountNames: usage.accountNames, namesKnown: usage.namesKnown).map(\.name) == ["Claude 1"])
    #expect(usage.limits?.claudeAccounts.first?.title(using: usage.accountNames) == "Account 1")
}

@MainActor private func wireAPI(_ host: String, holdConfig: Bool, configOutcomes: [Bool]) throws -> OCAPI {
    let url = try #require(URL(string: "https://\(host)"))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DelayedAccountNameWire.self]
    configuration.timeoutIntervalForRequest = 10
    DelayedAccountNameWire.reset(host, holdConfig: holdConfig, configOutcomes: configOutcomes)
    return try OCAPI(baseURL: url, token: "fixture-only", transport: URLSession(configuration: configuration))
}

#if os(macOS)
@MainActor @Observable private final class UsageRowState {
    var rings: OCUsageRings
    init(_ rings: OCUsageRings) { self.rings = rings }
}

private struct UsageRowHost: View {
    let state: UsageRowState
    let now: Date
    var body: some View {
        OCUsageRow(rings: state.rings, now: now)
    }
}

@MainActor @Test func usageRowKeepsTheSameHeightWhenTheNameArrives() async throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let limits = try #require(OCUsageLimits(["providers": [
        ["provider": "claude-agent", "name": "Claude", "accounts": [
            ["id": "claude-1", "ordinal": 1, "checkedAt": 1_798_054_190_000,
             "windows": [["id": "week", "percent": 10]]],
        ]],
    ]]))
    let names = OCClaudeAccountNames([
        "providers": ["claude-agent": ["settings": ["unboundAccountNames": ["claude-1": "Harbor"]]]],
    ])
    let pending = OCUsageRings.accounts(limits.gauges(accountNames: nil, namesKnown: false, now: now))
    let named = OCUsageRings.accounts(limits.gauges(accountNames: names, namesKnown: true, now: now))

    _ = NSApplication.shared
    let state = UsageRowState(pending)
    let host = NSHostingView(rootView: UsageRowHost(state: state, now: now).frame(width: 360))
    host.frame = NSRect(x: 0, y: 0, width: 360, height: 240)
    host.layoutSubtreeIfNeeded()
    let before = host.fittingSize.height
    state.rings = named
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(30))
    host.layoutSubtreeIfNeeded()
    let after = host.fittingSize.height
    #expect(before > 0 && before == after, "The row changed height from \(before) to \(after) when the name arrived.")
}
#endif

private final class DelayedAccountNameWire: URLProtocol {
    private struct State {
        var holdConfig = false
        var configOutcomes: [Bool] = []
        var readReached = false
        var released = false
    }
    private static let states = Mutex<[String: State]>([:])

    static func reset(_ host: String, holdConfig: Bool, configOutcomes: [Bool]) {
        states.withLock { $0[host] = State(holdConfig: holdConfig, configOutcomes: configOutcomes) }
    }
    static func remove(_ host: String) { states.withLock { _ = $0.removeValue(forKey: host) } }
    static func readReached(_ host: String) -> Bool { states.withLock { $0[host]?.readReached ?? false } }
    private static func released(_ host: String) -> Bool { states.withLock { $0[host]?.released ?? true } }
    static func release(_ host: String) {
        states.withLock { $0[host, default: State()].released = true }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let path = url.path
        var status = 200
        var body = Data("{}".utf8)
        var contentType = "application/json"
        if path.contains("/api/rpc/unbound.limits/listLimits") {
            body = Data("""
            {"output":{"alerts":true,"providers":[{"provider":"claude-agent","name":"Claude","readable":true,"accounts":[
              {"id":"claude-1","ordinal":1,"state":"ok","checkedAt":1798054190000,
               "windows":[{"id":"5h","label":"5 hours","percent":10,"reached":false}]}
            ],"windows":[],"checkedAt":1798054190000}]}}
            """.utf8)
        } else if path == "/api/config" {
            body = Data(#"[{"type":"directory","path":"/fixture/.config/opencode"}]"#.utf8)
        } else if path.hasPrefix("/api/fs/read/") {
            let hold = Self.states.withLock { state -> Bool in
                state[host]?.readReached = true
                return state[host]?.holdConfig ?? false
            }
            if hold {
                while !Self.released(host) { Thread.sleep(forTimeInterval: 0.005) }
            }
            let success = Self.states.withLock { state -> Bool in
                guard var current = state[host], !current.configOutcomes.isEmpty else { return true }
                let next = current.configOutcomes.removeFirst()
                state[host] = current
                return next
            }
            if success {
                body = Data(#"{"providers":{"claude-agent":{"settings":{"unboundAccountNames":{"claude-1":"Harbor"}}}}}"#.utf8)
            } else {
                status = 503
                body = Data("{}".utf8)
            }
        } else if path.contains("getFallbacks") {
            status = 404
            contentType = "text/plain"
            body = Data("{}".utf8)
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": contentType]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
