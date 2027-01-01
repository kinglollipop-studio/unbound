import Foundation

enum OCArtifactSourceFixture {
    static let length = 484 * 1_024
    static let beginning = "first 🔍\r\nsecond café\r\n"
    static let ending = "\r\nlast e\u{301} 🧪\r\n"

    static func multiline(bytes: Int = length) -> String {
        let row = "let value = \"This is fixture text only; not a real file.\"\r\n"
        let inside = bytes - beginning.utf8.count - ending.utf8.count
        return beginning + String(repeating: row, count: inside / row.utf8.count)
            + String(repeating: "x", count: inside % row.utf8.count) + ending
    }

    static var minified: String {
        let start = "{\"value\":\"é🔍"
        let end = "\"}"
        return start + String(repeating: "x", count: length - start.utf8.count - end.utf8.count) + end
    }
}

#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

/// Runs unchanged on the old and new renderer. OC_BENCH_SOURCE=1 opts into timing;
/// OC_BENCH_SOURCE_MINIFIED=1 includes the potentially slow single-paragraph case.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OC_BENCH_SOURCE"] == "1"))
@MainActor
struct OCArtifactSourceBenchmarkTests {
    @Test(arguments: [4 * 1_024, OCArtifactSourceFixture.length])
    func multilineSource(bytes: Int) async throws {
        try await measure("multiple lines", OCArtifactSourceFixture.multiline(bytes: bytes))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OC_BENCH_SOURCE_MINIFIED"] == "1"))
    func singleParagraphSource() async throws {
        try await measure("single paragraph", OCArtifactSourceFixture.minified)
    }

    private func measure(_ label: String, _ text: String) async throws {
        let path = "fixture.md"
        let info: OCValue = ["id": "art_source_fixture", "title": "Source timing fixture",
                             "entry": .string(path), "provider": "local"]
        let content: OCValue = ["data": ["info": info, "files": .object([path: .string(text)])]]
        let reading = OCArtifactReading(.init(path: path, source: true), publication: content)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SourceFixtureOffline.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://source-fixture.invalid")), token: "fixture",
                            transport: URLSession(configuration: config))
        let item = try #require(OCArtifactItem(published: info, workspace: nil))
        let host = NSHostingView(rootView: OCArtifactDetail(library: OCArtifactLibrary(api: api), item: item, pane: .init(close: {}))
            .environment(\.ocArtifactReading, reading)
            .environment(\.duetPalette, DuetPalette.resolved(for: .light, theme: .unbound)))
        let screen = try #require(NSScreen.screens.first)
        let window = NSWindow(contentRect: NSRect(x: screen.frame.maxX + 1024, y: screen.frame.maxY + 1024, width: 393, height: 640),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        let start = ContinuousClock.now
        var longest: Duration = .zero
        window.contentView = host
        window.orderBack(nil)
        var before = start
        while start.duration(to: .now) < .seconds(30) {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            longest = max(longest, before.duration(to: .now))
            if let scroll = scroll(in: host) {
                let view = scroll.documentView as? NSTextView
                let engine = view?.textLayoutManager == nil ? "legacy" : "TextKit 2"
                print("ARTIFACT SOURCE: \(label) bytes=\(text.utf8.count) engine=\(engine) longest-open-step=\(longest)")
                if ProcessInfo.processInfo.environment["OC_BENCH_SOURCE_EXPECT_TEXTKIT2"] == "1" {
                    #expect(view?.textLayoutManager != nil)
                }
                return
            }
            before = .now
            try await Task.sleep(for: .milliseconds(5))
            longest = max(longest, before.duration(to: .now))
            before = .now
        }
        Issue.record("The source fixture did not become scrollable.")
    }

    private func scroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 1_000 { return scroll }
        return view.subviews.lazy.compactMap(scroll(in:)).first
    }
}

private final class SourceFixtureOffline: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
#endif
