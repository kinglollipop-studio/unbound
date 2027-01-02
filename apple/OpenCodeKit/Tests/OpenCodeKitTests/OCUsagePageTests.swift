import Foundation
import Testing
@testable import OpenCodeKit

#if os(macOS)
import AppKit
import SwiftUI
import Synchronization
#endif

@Test @MainActor func resettingUsageReadTicketsRejectsOldRepliesAndRefreshes() throws {
    var reads = OCUsagePage.Reads()
    let cachedRead = reads.begin(fresh: false)
    let cached = try #require(cachedRead)
    let freshRead = reads.begin(fresh: true, after: cached)
    let fresh = try #require(freshRead)

    reads = OCUsagePage.Reads()
    let openingRefresh = reads.begin(fresh: true, after: cached)
    #expect(openingRefresh == nil)
    #expect(!reads.canPublish(fresh))

    let laterRead = reads.begin(fresh: true)
    let later = try #require(laterRead)
    reads.finish(fresh)
    let overlap = reads.begin(fresh: false)
    #expect(overlap == nil)
    #expect(reads.canPublish(later))
}

#if os(macOS)
@Test(arguments: [false, true])
@MainActor func openingPlansStartsFreshLimitsWhileFallbackIsPending(limitsMissing: Bool) async throws {
    let host = "\(limitsMissing ? "missing" : "ready")-\(UUID().uuidString.lowercased()).invalid"
    let url = try #require(URL(string: "https://\(host)"))
    let hostname = try #require(url.host)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [OpeningPlansWire.self]
    configuration.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: configuration)
    let api = try OCAPI(baseURL: url, token: "fixture-only", transport: session)
    OpeningPlansWire.requests.withLock { $0[hostname] = [] }
    defer { OpeningPlansWire.requests.withLock { _ = $0.removeValue(forKey: hostname) } }

    _ = NSApplication.shared
    let view = NSHostingView(rootView: OCUsagePage(api: api, directory: "/fixture"))
    let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 480, height: 400),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    window.orderFrontRegardless()
    defer {
        window.contentView = nil
        window.close()
    }

    let deadline = ContinuousClock.now + .seconds(4)
    let expected: [OpeningPlansWire.Read] = limitsMissing ? [.cached, .inventory, .fresh, .inventory] : [.cached, .fresh]
    var seen: [OpeningPlansWire.Read]
    repeat {
        view.layoutSubtreeIfNeeded()
        seen = OpeningPlansWire.requests.withLock { $0[hostname] ?? [] }
        if seen.contains(.fallback), seen.filter({ $0 != .fallback }) == expected { break }
        try await Task.sleep(for: .milliseconds(10))
    } while ContinuousClock.now < deadline

    // The fixture never replies to fallback. The fresh limit request must still
    // follow the cached reading (and its absence check, when there is no plugin).
    #expect(seen.contains(.fallback))
    #expect(seen.filter { $0 != .fallback } == expected)
}

private final class OpeningPlansWire: URLProtocol {
    enum Read: Equatable, Sendable { case cached, fresh, inventory, fallback }
    static let requests = Mutex<[String: [Read]]>([:])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let read: Read
        let status: Int
        let reply: String
        switch url.path {
        case "/api/rpc/unbound.limits/listLimits":
            guard let body = requestBody(),
                  let json = try? JSONDecoder().decode(OCValue.self, from: body),
                  let fresh = json["input"]["fresh"].bool else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            read = fresh ? .fresh : .cached
            if host.hasPrefix("missing-") {
                status = 400
                reply = #"{"_tag":"RpcError","type":"rpc.unavailable"}"#
            } else {
                status = 200
                reply = #"{"output":{"alerts":true,"providers":[]}}"#
            }
        case "/api/plugin":
            read = .inventory
            status = 200
            reply = #"{"data":[{"id":"unbound.fallback"}]}"#
        case "/api/rpc/unbound.fallback/getFallbacks":
            Self.requests.withLock { _ = $0[host]?.append(.fallback) }
            return
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.requests.withLock { _ = $0[host]?.append(read) }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}
@Test @MainActor func openingPlansRefreshesCreditRowsBeyondTheCachedReading() async throws {
    let host = "balances-\(UUID().uuidString.lowercased()).invalid"
    let url = try #require(URL(string: "https://\(host)"))
    let hostname = try #require(url.host)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [BalanceRefreshWire.self]
    configuration.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: configuration)
    let api = try OCAPI(baseURL: url, token: "fixture-only", transport: session)
    BalanceRefreshWire.requests.withLock { $0[hostname] = [] }
    defer { BalanceRefreshWire.requests.withLock { _ = $0.removeValue(forKey: hostname) } }

    _ = NSApplication.shared
    let view = NSHostingView(rootView: OCUsagePage(api: api, directory: "/fixture"))
    let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 417, height: 852),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.contentView = view
    window.orderBack(nil)
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    defer {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
    }

    let deadline = ContinuousClock.now + .seconds(5)
    var sawFresh = false
    repeat {
        window.contentView?.layoutSubtreeIfNeeded()
        if BalanceRefreshWire.containsText(window, "$8.42 left") { sawFresh = true; break }
        try await Task.sleep(for: .milliseconds(20))
    } while ContinuousClock.now < deadline

    let seen = BalanceRefreshWire.requests.withLock { $0[hostname] ?? [] }
    #expect(seen.contains(.cached) && seen.contains(.fresh))
    #expect(sawFresh, "Opening Plans and limits did not show the freshly read balance.")
}

private final class BalanceRefreshWire: URLProtocol {
    enum Read: Equatable, Sendable { case cached, fresh, fallback }
    static let requests = Mutex<[String: [Read]]>([:])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let reply: String
        switch url.path {
        case "/api/rpc/unbound.limits/listLimits":
            guard let body = requestBody(),
                  let json = try? JSONDecoder().decode(OCValue.self, from: body),
                  let fresh = json["input"]["fresh"].bool else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            Self.requests.withLock { _ = $0[host]?.append(fresh ? .fresh : .cached) }
            status = 200
            let row = fresh
                ? #"{"provider":"openuncensored","name":"OpenUncensored","kind":"credit","state":"ok","balance":{"left":8.42,"currency":"USD"},"plan":null,"note":null,"billingUrl":"https://openuncensored.com/credits","checkedAt":1798054190000}"#
                : #"{"provider":"openuncensored","name":"OpenUncensored","kind":"credit","state":"near","balance":{"left":1.00,"currency":"USD"},"plan":null,"note":null,"billingUrl":"https://openuncensored.com/credits","checkedAt":1798054190000}"#
            reply = #"{"output":{"alerts":true,"providers":[],"balances":["# + row + "]}}"
        case "/api/rpc/unbound.fallback/getFallbacks":
            Self.requests.withLock { _ = $0[host]?.append(.fallback) }
            status = 404
            reply = "{}"
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func containsText(_ value: Any, _ needle: String, depth: Int = 0) -> Bool {
        guard depth < 40 else { return false }
        let item = value as AnyObject
        if let label = item.accessibilityLabel?(), label.contains(needle) { return true }
        if let title = item.accessibilityTitle?(), title.contains(needle) { return true }
        let selector = NSSelectorFromString("accessibilityValue")
        if item.responds(to: selector),
           let text = item.perform(selector)?.takeUnretainedValue() as? String,
           text.contains(needle) { return true }
        let children = ((item.accessibilityChildren?() ?? nil) ?? []) as [Any]
        return children.contains { containsText($0, needle, depth: depth + 1) }
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}

@Test @MainActor func openingPlansShowsNewFlatPlansAndCountedUsageAboveCredits() async throws {
    let host = "flat-\(UUID().uuidString.lowercased()).invalid"
    let url = try #require(URL(string: "https://\(host)"))
    let hostname = try #require(url.host)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FlatPlanRefreshWire.self]
    configuration.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: configuration)
    let api = try OCAPI(baseURL: url, token: "fixture-only", transport: session)
    FlatPlanRefreshWire.requests.withLock { $0[hostname] = [] }
    defer { FlatPlanRefreshWire.requests.withLock { _ = $0.removeValue(forKey: hostname) } }

    _ = NSApplication.shared
    let view = NSHostingView(rootView: OCUsagePage(api: api, directory: "/fixture"))
    let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 417, height: 1_200),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.contentView = view
    window.orderBack(nil)
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    defer {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
    }

    let deadline = ContinuousClock.now + .seconds(5)
    var sawFlatPlans = false
    repeat {
        window.contentView?.layoutSubtreeIfNeeded()
        if BalanceRefreshWire.containsText(window, "9.2B"), BalanceRefreshWire.containsText(window, "Example 2") {
            sawFlatPlans = true
            break
        }
        try await Task.sleep(for: .milliseconds(20))
    } while ContinuousClock.now < deadline

    #expect(sawFlatPlans, "Opening Plans and limits did not show the newly added flat plans.")
    #expect(BalanceRefreshWire.containsText(window, "Example 1"))
    #expect(BalanceRefreshWire.containsText(window, "Example 2"))
    #expect(BalanceRefreshWire.containsText(window, "No usage limit"))
    #expect(BalanceRefreshWire.containsText(window, "$0.99"))
    #expect(BalanceRefreshWire.containsText(window, "$1.00"))
    #expect(BalanceRefreshWire.containsText(window, "Example (pay as you go)"))
    #expect(BalanceRefreshWire.containsText(window, "$8.42 left"))
    #expect(!BalanceRefreshWire.containsText(window, "No subscriptions"))
    #expect(BalanceRefreshWire.containsText(window, "Counted on this server"))
    #expect(BalanceRefreshWire.containsText(window, "Answering now"))
    #expect(BalanceRefreshWire.containsText(window, "3 of 16"))
    #expect(BalanceRefreshWire.containsText(window, "Waiting"))
    #expect(BalanceRefreshWire.containsText(window, "Peak today"))
    #expect(BalanceRefreshWire.containsText(window, "0 of 16"))
    #expect(BalanceRefreshWire.containsText(window, "Counting since"))
    let seen = FlatPlanRefreshWire.requests.withLock { $0[hostname] ?? [] }
    #expect(seen.contains(.cached) && seen.contains(.fresh))
}

@Test @MainActor func failedRefreshHidesLiveAgentCounts() async throws {
    let host = "stale-live-\(UUID().uuidString.lowercased()).invalid"
    let url = try #require(URL(string: "https://\(host)"))
    let hostname = try #require(url.host)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FailingRefreshWire.self]
    configuration.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: configuration)
    let api = try OCAPI(baseURL: url, token: "fixture-only", transport: session)
    FailingRefreshWire.requests.withLock { $0[hostname] = [] }
    defer { FailingRefreshWire.requests.withLock { _ = $0.removeValue(forKey: hostname) } }

    _ = NSApplication.shared
    let view = NSHostingView(rootView: OCUsagePage(api: api, directory: "/fixture"))
    let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 417, height: 1_200),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.contentView = view
    window.orderBack(nil)
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    defer {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
    }

    let deadline = ContinuousClock.now + .seconds(5)
    var sawFailedRefresh = false
    repeat {
        window.contentView?.layoutSubtreeIfNeeded()
        let seen = FailingRefreshWire.requests.withLock { $0[hostname] ?? [] }
        if seen.contains(.cached), seen.contains(.fresh), BalanceRefreshWire.containsText(window, "Example 1") {
            sawFailedRefresh = true
            break
        }
        try await Task.sleep(for: .milliseconds(20))
    } while ContinuousClock.now < deadline

    #expect(sawFailedRefresh, "The page should have tried a fresh reading and failed.")
    #expect(BalanceRefreshWire.containsText(window, "42"))
    #expect(!BalanceRefreshWire.containsText(window, "Answering now"), "A failed refresh hides live agent counts.")
    #expect(!BalanceRefreshWire.containsText(window, "3 of 16"))
}


private final class FailingRefreshWire: URLProtocol {
    enum Read: Equatable, Sendable { case cached, fresh }
    static let requests = Mutex<[String: [Read]]>([:])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if url.path.hasSuffix("/unbound.fallback/getFallbacks") {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        guard url.path == "/api/rpc/unbound.limits/listLimits", let body = requestBody(),
              let json = try? JSONDecoder().decode(OCValue.self, from: body),
              let fresh = json["input"]["fresh"].bool else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        Self.requests.withLock { _ = $0[host]?.append(fresh ? .fresh : .cached) }
        let status = fresh ? 500 : 200
        let plan = ##"{"provider":"example-plan","name":"Example 1","group":"example","kind":"plan","state":"ok","balance":{"left":0.99,"currency":"USD"},"plan":{"name":"Plan"},"note":null,"usage":{"counted":"server","timeZone":"America/New_York","today":{"answers":42,"tokens":231000000,"costUsd":12.1},"last7Days":{"answers":1204,"tokens":9200000000,"costUsd":176.3},"wait":{"averageMs":2100,"samples":38,"minutes":15},"live":{"limit":16,"answering":3,"waiting":2,"peak":12,"peakSince":1798054190000}},"billingUrl":"https://billing.example.com/credits","checkedAt":1798054190000}"##
        let reply = fresh
            ? ##"{"error":"Fixture refresh failed"}"##
            : ##"{"output":{"alerts":true,"providers":[],"balances":["## + plan + ##"]}}"##
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}

private final class FlatPlanRefreshWire: URLProtocol {
    enum Read: Equatable, Sendable { case cached, fresh, fallback }
    static let requests = Mutex<[String: [Read]]>([:])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let reply: String
        switch url.path {
        case "/api/rpc/unbound.limits/listLimits":
            guard let body = requestBody(),
                  let json = try? JSONDecoder().decode(OCValue.self, from: body),
                  let fresh = json["input"]["fresh"].bool,
                  let timeZone = json["input"]["timeZone"].string, !timeZone.isEmpty else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            Self.requests.withLock { _ = $0[host]?.append(fresh ? .fresh : .cached) }
            status = 200
            let credit = #"{"provider":"other-credit","name":"Other Credit","group":"other","kind":"credit","state":"ok","balance":{"left":8.42,"currency":"USD"},"plan":null,"note":null,"billingUrl":"https://other.example.com/credits","checkedAt":1798054190000}"#
            let paygo = #"{"provider":"example-paygo","name":"Example (pay as you go)","group":"example","kind":"credit","state":"ok","balance":{"left":0.99,"currency":"USD"},"plan":null,"note":null,"billingUrl":"https://billing.example.com/credits","checkedAt":1798054190000}"#
            let busy = #"{"provider":"example-plan","name":"Example 1","group":"example","kind":"plan","state":"ok","balance":{"left":0.99,"currency":"USD"},"plan":{"name":"Plan"},"note":null,"usage":{"counted":"server","timeZone":"America/New_York","today":{"answers":42,"tokens":231000000,"costUsd":12.1},"last7Days":{"answers":1204,"tokens":9200000000,"costUsd":176.3},"wait":{"averageMs":2100,"samples":38,"minutes":15},"live":{"limit":16,"answering":3,"waiting":2,"peak":12,"peakSince":1798054190000}},"billingUrl":"https://billing.example.com/credits","checkedAt":1798054190000}"#
            let unused = #"{"provider":"example-plan-2","name":"Example 2","group":"example","kind":"plan","state":"ok","balance":{"left":1,"currency":"USD"},"plan":{"name":"Plan"},"note":null,"usage":{"counted":"server","timeZone":"America/New_York","today":{"answers":0,"tokens":0,"costUsd":0},"last7Days":{"answers":0,"tokens":0,"costUsd":0},"live":{"limit":16,"answering":0,"waiting":0,"peak":0}},"billingUrl":"https://billing.example.com/credits","checkedAt":1798054190000}"#
            reply = fresh
                ? #"{"output":{"alerts":true,"providers":[],"balances":["# + credit + "," + paygo + "," + busy + "," + unused + "]}}"
                : #"{"output":{"alerts":true,"providers":[],"balances":["# + credit + "]}}"
        case "/api/rpc/unbound.fallback/getFallbacks":
            Self.requests.withLock { _ = $0[host]?.append(.fallback) }
            status = 404
            reply = "{}"
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}
#endif
