#if os(macOS)
import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized) @MainActor
struct OCFileAudioPanelMacTests {
    @Test(.timeLimit(.minutes(1))) func filesPanelAudioYieldsTheMicrophone() async throws {
        _ = NSApplication.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AudioPanelWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://files-fixture.invalid")),
                            token: "fixture-only", transport: URLSession(configuration: configuration))
        let workspace = OCWorkspace(api: api, profile: "audio-panel-" + UUID().uuidString)
        workspace.home = "/Projects/Fixture"
        workspace.deactivate()
        let app = OpenCodeApplication()
        app.workspace = workspace
        let palette = DuetPalette.resolved(for: .light, theme: .unbound)
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        try #require(!bounds.isNull)
        let host = NSHostingView(rootView: AnyView(OCPanelView(app: app, workspace: workspace, panel: .files)
            .environment(\.duetPalette, palette)
            .environment(\.scenePhase, .active)
            .environment(\.accessibilityEnabled, true)
            .frame(width: 700, height: 600)))
        host.wantsLayer = true
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: 700, height: 600)),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: bounds.maxX + 4096, y: bounds.maxY + 4096))
        window.contentView = host
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        window.orderFrontRegardless()
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            workspace.deactivate()
            _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
        }

        func nodes() -> [NSObject] {
            var found: [NSObject] = []
            var seen = Set<ObjectIdentifier>()
            var pending: [Any] = [window, host]
            while let node = pending.popLast() {
                guard let object = node as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { continue }
                found.append(object)
                if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
                   let children = object.perform(#selector(NSAccessibilityProtocol.accessibilityChildren))?
                    .takeUnretainedValue() as? [Any] {
                    pending.append(contentsOf: children)
                }
            }
            return found
        }
        func element(_ id: String) -> NSObject? { nodes().first { node in
            node.responds(to: #selector(NSAccessibilityProtocol.accessibilityIdentifier))
                && node.perform(#selector(NSAccessibilityProtocol.accessibilityIdentifier))?
                    .takeUnretainedValue() as? String == id
        } }
        func summary() -> String {
            func text(_ node: NSObject, _ selector: Selector) -> String? {
                guard node.responds(to: selector),
                      let value = node.perform(selector)?.takeUnretainedValue() as? String,
                      !value.isEmpty else { return nil }
                return value
            }
            let described = nodes().map { node -> String in
                let id = text(node, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) ?? "-"
                let label = text(node, #selector(NSAccessibilityProtocol.accessibilityLabel)) ?? "-"
                return "\(type(of: node))[\(id)|\(label)]"
            }
            return "Accessibility tree: \(described.joined(separator: ", ")). Requests: \(AudioPanelWire.log)."
        }
        func until(_ description: String, _ condition: () -> NSObject?) async throws -> NSObject {
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                window.displayIfNeeded()
                host.layoutSubtreeIfNeeded()
                if let found = condition() { return found }
                try await Task.sleep(for: .milliseconds(25))
            }
            return try #require(condition(), "Timed out waiting for \(description). \(summary())")
        }
        func flag(_ native: NSObject, _ selector: Selector) -> Bool {
            guard native.responds(to: selector), let implementation = native.method(for: selector) else { return false }
            typealias AXBoolMethod = @convention(c) (AnyObject, Selector) -> ObjCBool
            return unsafeBitCast(implementation, to: AXBoolMethod.self)(native, selector).boolValue
        }
        func press(_ native: NSObject) -> Bool {
            flag(native, #selector(NSAccessibilityProtocol.accessibilityPerformPress))
        }

        func listView(in view: NSView) -> NSTableView? {
            if let list = view as? NSTableView { return list }
            return view.subviews.lazy.compactMap { listView(in: $0) }.first
        }
        let list = try #require(try await until("the Files list") {
            listView(in: host).flatMap { $0.numberOfRows > 0 ? $0 : nil }
        } as? NSTableView, "The Files panel should list its entries.")
        let row = list.convert(list.rect(ofRow: 0), to: nil)
        var clicks = 0
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            clicks += 1
            let event = try #require(NSEvent.mouseEvent(with: kind, location: CGPoint(x: row.midX, y: row.midY),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: clicks, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        func playControl() -> NSObject? {
            if let identified = element("files.audio.toggle") { return identified }
            return nodes().first { node in
                guard node.responds(to: #selector(NSAccessibilityProtocol.accessibilityLabel)),
                      node.perform(#selector(NSAccessibilityProtocol.accessibilityLabel))?
                        .takeUnretainedValue() as? String == "Play" else { return false }
                return node.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
            }
        }
        let toggle = try await until("the audio player controls") { playControl() }
        try #require(toggle.responds(to: #selector(NSAccessibilityProtocol.isAccessibilityEnabled)),
                     "The Play control must report whether it is enabled.")
        #expect(!flag(toggle, #selector(NSAccessibilityProtocol.isAccessibilityEnabled)),
                "Play must stay disabled while a call or dictation holds the microphone.")
    }
}

private final class AudioPanelWire: URLProtocol {
    private static let audio = OCVoiceWAV.file(Data(count: 32_000))
    private static let list = Data(#"{"data":[{"path":"Synthetic tone.wav","type":"file"}]}"#.utf8)
    private static let entries = Mutex<[String]>([])
    static var log: [String] { entries.withLock { $0 } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "files-fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        let method = request.httpMethod ?? "?"
        let queryText = url.query(percentEncoded: false) ?? ""
        let line = method + " " + url.path + "?" + queryText
        Self.entries.withLock { $0.append(line) }
        let status: Int
        let bytes: Data
        let type: String
        if request.httpMethod == "GET", url.path == "/api/fs/list",
           query.contains(URLQueryItem(name: "location[directory]", value: "/Projects/Fixture")) {
            status = 200
            bytes = Self.list
            type = "application/json"
        } else if request.httpMethod == "GET",
                  query.contains(URLQueryItem(name: "location[directory]", value: "/Projects/Fixture")),
                  url.path == "/api/fs/read/Synthetic tone.wav" {
            status = 200
            bytes = Self.audio
            type = "audio/wav"
        } else {
            status = 404
            bytes = Data()
            type = "application/octet-stream"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Length": String(bytes.count),
                                                            "Content-Type": type]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
