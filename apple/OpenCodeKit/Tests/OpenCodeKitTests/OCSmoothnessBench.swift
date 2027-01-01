import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Timings for the conversation screen. Set OC_BENCH=1 to run them.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OC_BENCH"] == "1")) @MainActor
struct OCSmoothnessBench {
    private static let paragraph = """
    The release check finished and **three of the four** steps passed. The last one needs a look at \
    `deploy/config.toml` before it can run again, and [the notes](https://example.com/notes) explain why.
    """

    private static func reply(_ index: Int) -> String {
        var text = "## Result \(index)\n\n" + paragraph
        if index % 2 == 0 { text += "\n\n- First item with **bold** text\n- Second item with `code`\n- Third item\n\n" + paragraph }
        if index % 5 == 0 { text += "\n\n```swift\n" + (0..<12).map { "let value\($0) = \($0) * 2" }.joined(separator: "\n") + "\n```" }
        return text
    }

    private static func row(_ index: Int, text: String? = nil, finished: Bool = true) throws -> OCMessage {
        let id = String(format: "msg_%04d", index)
        if index % 2 == 0, text == nil {
            return try OCMessage(raw: ["id": .string(id), "type": "user", "text": .string("Question \(index): what is left before release?")])
        }
        var raw: OCValue = ["id": .string(id), "type": "assistant",
                            "content": [["type": "text", "text": .string(text ?? reply(index))]]]
        if finished { raw["finish"] = "stop" }
        return try OCMessage(raw: raw)
    }

    private func fixture() throws -> (OpenCodeApplication, OCWorkspace, OCThread, OCThread) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OCBenchOffline.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: config))
        let workspace = OCWorkspace(api: api, profile: "bench-" + UUID().uuidString)
        var threads: [OCThread] = []
        for name in ["ses_a", "ses_b"] {
            let session = try OCSession(raw: ["id": .string(name), "title": .string(name), "location": ["directory": "/fixture"]])
            workspace.sessions.append(session)
            workspace.select(session)
            let thread = try #require(workspace.thread)
            thread.rows = try (0..<60).map { try Self.row($0) }
            thread.loaded = true
            thread.connected = true
            threads.append(thread)
        }
        let app = OpenCodeApplication()
        app.workspace = workspace
        return (app, workspace, threads[0], threads[1])
    }

    private func report(_ name: String, _ samples: [Double]) {
        let sorted = samples.sorted()
        guard !sorted.isEmpty else { return }
        func at(_ part: Double) -> String { String(format: "%.1f", sorted[min(sorted.count - 1, Int(Double(sorted.count) * part))]) }
        print("BENCH \(name): n=\(sorted.count) median=\(at(0.5))ms p95=\(at(0.95))ms max=\(at(1))ms")
    }

    private func timed(_ work: () throws -> Void) rethrows -> Double {
        let start = ContinuousClock.now
        try work()
        let took = start.duration(to: .now).components
        return Double(took.seconds) * 1_000 + Double(took.attoseconds) / 1e15
    }

    @Test func conversation() async throws {
        let (app, workspace, _, thread) = try fixture()
        var stage: OCBenchStage?
        report("open a 60-message conversation", try timedOpen(&stage, app, workspace, thread))
        let window = try #require(stage)
        for _ in 0..<20 { window.settle(); try await Task.sleep(for: .milliseconds(10)) }

        // A reply that grows by about four words at a time.
        let words = (0..<4).map { Self.reply($0 * 10 + 5) }.joined(separator: "\n\n").split(separator: " ", omittingEmptySubsequences: false)
        workspace.isOnline = true
        thread.active = [thread.id]
        var samples: [Double] = []
        let base = thread.rows
        for count in stride(from: 4, through: words.count, by: 4) {
            let text = words[..<count].joined(separator: " ")
            let next = base + [try Self.row(61, text: text, finished: false)]
            samples.append(timed { thread.rows = next; window.settle() })
            try await Task.sleep(for: .milliseconds(2))
        }
        report("grow the last reply", samples)

        samples = []
        for _ in 0..<40 {
            samples.append(timed { thread.active = thread.active.isEmpty ? [thread.id] : []; window.settle() })
        }
        report("change only the activity state", samples)

        samples = []
        for letter in 0..<40 {
            samples.append(timed { thread.composer.text += letter % 6 == 0 ? " " : "a"; window.settle() })
        }
        report("type one letter", samples)

        samples = []
        for step in 0..<120 {
            samples.append(timed { window.scroll(to: Double(step) / 120); window.settle() })
        }
        report("scroll one step", samples)
    }

    private func timedOpen(_ stage: inout OCBenchStage?, _ app: OpenCodeApplication, _ workspace: OCWorkspace,
                           _ thread: OCThread) throws -> [Double] {
        var samples: [Double] = []
        for _ in 0..<5 {
            samples.append(timed {
                stage = OCBenchStage(OCChat(app: app, workspace: workspace, thread: thread, showMenu: true,
                                            toggleSidebar: {}, editorFocused: .constant(false)))
                stage?.settle()
            })
        }
        return samples
    }

    @Test func parsing() {
        let text = (0..<4).map { Self.reply($0 * 10 + 5) }.joined(separator: "\n\n")
        report("parse one long reply", (0..<50).map { _ in
            timed {
                for block in OCTranscriptBlock.parse(text) {
                    if case .prose(let prose) = block { _ = OCTranscriptBlock.styled(prose) }
                }
            }
        })
    }
}

@MainActor
private final class OCBenchStage {
    #if os(macOS)
    private let window: NSWindow
    private let host: NSView
    init<Content: View>(_ content: Content) {
        host = NSHostingView(rootView: content.frame(width: 393, height: 800))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 393, height: 800), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
    }
    func settle() {
        RunLoop.main.run(until: Date())
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        CATransaction.flush()
    }
    func scroll(to part: Double) {
        guard let view = Self.scroller(host), let document = view.documentView else { return }
        let range = max(0, document.frame.height - view.contentView.bounds.height)
        view.contentView.scroll(to: NSPoint(x: 0, y: range * part))
        view.reflectScrolledClipView(view.contentView)
    }
    private static func scroller(_ view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView, (found.documentView?.frame.height ?? 0) > 1_000 { return found }
        return view.subviews.lazy.compactMap(scroller).first
    }
    #else
    private let window: UIWindow
    private let host: UIViewController
    init<Content: View>(_ content: Content) {
        host = UIHostingController(rootView: content)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.isHidden = false
    }
    func settle() {
        RunLoop.main.run(until: Date())
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        CATransaction.flush()
    }
    func scroll(to part: Double) {
        guard let view = Self.scroller(host.view) else { return }
        view.contentOffset.y = max(0, view.contentSize.height - view.bounds.height) * part
    }
    private static func scroller(_ view: UIView) -> UIScrollView? {
        if let found = view as? UIScrollView, found.contentSize.height > 1_000 { return found }
        return view.subviews.lazy.compactMap(scroller).first
    }
    #endif
}

private final class OCBenchOffline: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
