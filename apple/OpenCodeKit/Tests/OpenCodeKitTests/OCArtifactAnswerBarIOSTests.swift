#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import OpenCodeKit

@MainActor struct OCArtifactAnswerBarIOSTests {
    @Test(.timeLimit(.minutes(5))) func capturesPhoneAndTabletAnswerBarPictures() async throws {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "answer-bar-pictures", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        for dark in [false, true] {
            let theme = dark ? "dark" : "light"
            let fixture = try IOSAnswerBarFixture(expected: 6)
            defer { fixture.close() }
            try await fixture.show(dark: dark)
            try await Task.sleep(for: .milliseconds(700))
            try fixture.capture(to: folder.appending(path: "\(name)-\(theme)-before-first-answer.png"))
            try await fixture.chooseFirstOption()
            let _: Bool = try await fixture.until("one of six") {
                fixture.element("artifacts.answers.summary").map { fixture.label(of: $0) } == "1 of 6 answered" ? true : nil
            }
            try await Task.sleep(for: .milliseconds(600))
            try fixture.capture(to: folder.appending(path: "\(name)-\(theme)-after-1-of-6.png"))
            try fixture.openList()
            let _: Bool = try await fixture.until("the answers list") {
                fixture.element("artifacts.answers.list.send") != nil ? true : nil
            }
            try await Task.sleep(for: .milliseconds(800))
            try fixture.capture(to: folder.appending(path: "\(name)-\(theme)-list-open.png"))
            try fixture.closeList()
            let _: Bool = try await fixture.until("the list to close") {
                fixture.element("artifacts.answers.list.send") == nil && fixture.element("artifacts.answers.summary") != nil ? true : nil
            }
            try await Task.sleep(for: .milliseconds(600))
            for step in 1..<6 {
                try await fixture.nextQuestion(expecting: step)
                try await fixture.chooseFirstOption()
                let expected = step == 5 ? "All 6 answered" : "\(step + 1) of 6 answered"
                let _: Bool = try await fixture.until(expected) {
                    fixture.element("artifacts.answers.summary").map { fixture.label(of: $0) } == expected ? true : nil
                }
            }
            try await Task.sleep(for: .milliseconds(700))
            try fixture.capture(to: folder.appending(path: "\(name)-\(theme)-all-answered.png"))
            let send = try #require(fixture.element("artifacts.answers.send", actionable: true))
            try #require(fixture.press(send))
            let _: Bool = try await fixture.until("answers sent") { fixture.element("artifacts.answers.sent") != nil ? true : nil }
            try await Task.sleep(for: .milliseconds(700))
            try fixture.capture(to: folder.appending(path: "\(name)-\(theme)-sent.png"))
        }
    }
}

@MainActor final class IOSAnswerBarFixture {
    let hostName: String
    let api: OCAPI
    let item: OCArtifactItem
    let workspace: OCWorkspace
    private let expected: Int?
    private var window: UIWindow?
    private var hosting: UIHostingController<AnyView>?
    private var root: UIViewController?

    init(expected: Int?) throws {
        let hostName = "answer-bar-\(UUID().uuidString.lowercased()).invalid"
        self.hostName = hostName
        self.expected = expected
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AnswerBarWire.self]
        api = try OCAPI(baseURL: #require(URL(string: "https://\(hostName)")), token: "fixture-only",
                        transport: URLSession(configuration: configuration))
        item = try #require(OCArtifactItem(published: AnswerBarWire.info, workspace: nil)).shown(in: "ses_reader_task")
        workspace = OCWorkspace(api: api, profile: "answer-bar-ios-" + UUID().uuidString)
        AnswerBarWire.fixtures.withLock { $0[hostName] = .init(expected: expected) }
    }

    func close() {
        window?.isHidden = true
        hosting?.view.removeFromSuperview()
        hosting?.removeFromParent()
        window = nil
        hosting = nil
        root = nil
        workspace.deactivate()
        api.transport.retire()
        _ = AnswerBarWire.fixtures.withLock { $0.removeValue(forKey: hostName) }
    }

    func show(dark: Bool) async throws {
        let author = try OCSession(raw: ["id": "ses_author"])
        let reader = try OCSession(raw: ["id": "ses_reader"])
        let task = try OCSession(raw: ["id": "ses_reader_task", "parentID": "ses_reader"])
        workspace.sessions = [author, reader, task]
        workspace.selected = author
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let bounds = scene.screen.bounds
        window.frame = bounds
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
        let root = UIViewController()
        root.view.frame = bounds
        root.view.backgroundColor = .clear
        window.rootViewController = root
        window.makeKeyAndVisible()
        let actions = OCArtifactActions(workspace: workspace, item: item, arrive: {})
        let hosting = UIHostingController(rootView: AnyView(OCArtifactDetail(library: OCArtifactLibrary(api: api), item: item,
                                                                            actions: actions, pane: OCArtifactPane(close: {}))
            .environment(\.duetPalette, DuetPalette.resolved(for: dark ? .dark : .light))
            .environment(\.colorScheme, dark ? .dark : .light)))
        hosting.view.backgroundColor = .clear
        window.layoutIfNeeded()
        root.addChild(hosting)
        root.view.addSubview(hosting.view)
        hosting.view.frame = bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hosting.didMove(toParent: root)
        self.window = window
        self.root = root
        self.hosting = hosting
        let _: WKWebView = try await until("the answer page") { self.pages.first { $0.url != nil } }
        let _: Bool = try await until("the page's first question") {
            let ready = try? await self.pageValue("return document.body && document.body.dataset.ready === '1' ? 'yes' : 'no'")
            return ready as? String == "yes" ? true : nil
        }
    }

    var pages: [WKWebView] {
        func find(_ view: UIView) -> [WKWebView] {
            if let web = view as? WKWebView { return [web] }
            return view.subviews.flatMap(find)
        }
        return window.map(find) ?? []
    }

    func pageValue(_ body: String) async throws -> Any? {
        let web = try #require(pages.first)
        return try await web.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
    }

    func chooseFirstOption() async throws {
        let _: Bool = try await until("an option button") {
            let value = try? await self.pageValue("return document.querySelector('button[data-value]') ? true : false")
            return value as? Bool == true ? true : nil
        }
        _ = try await pageValue("""
        const button = document.querySelector('button[data-value]');
        button.click();
        return true;
        """)
    }

    func nextQuestion(expecting index: Int) async throws {
        let _: Bool = try await until("the Next button for question \(index + 1)") {
            let ready = try? await self.pageValue("return document.getElementById('next') && !document.getElementById('next').disabled ? true : false")
            return ready as? Bool == true ? true : nil
        }
        _ = try await pageValue("document.getElementById('next').click(); return true;")
        let _: Bool = try await until("question \(index + 1)") {
            let current = try? await self.pageValue("return document.getElementById('step').textContent")
            return (current as? String)?.contains("\(index + 1) of 6") == true ? true : nil
        }
    }

    func openList() throws {
        let summary = try #require(element("artifacts.answers.summary", actionable: true))
        try #require(press(summary))
    }

    func closeList() throws {
        let done = try #require(element("artifacts.answers.list.done", actionable: true))
        try #require(press(done))
    }

    func label(of element: NSObject) -> String {
        let selector = NSSelectorFromString("accessibilityLabel")
        guard element.responds(to: selector) else { return "" }
        return element.perform(selector)?.takeUnretainedValue() as? String ?? ""
    }

    func element(_ identifier: String, actionable: Bool = false) -> NSObject? {
        func id(of object: NSObject) -> String? {
            let selector = NSSelectorFromString("accessibilityIdentifier")
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue() as? String
        }
        func find(_ node: Any, depth: Int, seen: inout Set<ObjectIdentifier>) -> NSObject? {
            guard depth < 50, let object = node as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            if id(of: object) == identifier,
               !actionable || ["accessibilityActivate", "accessibilityPerformPress"].contains(where: { object.responds(to: NSSelectorFromString($0)) }) {
                return object
            }
            let childrenSelector = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: childrenSelector),
               let children = object.perform(childrenSelector)?.takeUnretainedValue() as? [Any] {
                for child in children {
                    if let found = find(child, depth: depth + 1, seen: &seen) { return found }
                }
            }
            let elementsSelector = NSSelectorFromString("accessibilityElements")
            if object.responds(to: elementsSelector),
               let elements = object.perform(elementsSelector)?.takeUnretainedValue() as? [Any] {
                for child in elements {
                    if let found = find(child, depth: depth + 1, seen: &seen) { return found }
                }
            }
            if let view = object as? UIView {
                for child in view.subviews {
                    if let found = find(child, depth: depth + 1, seen: &seen) { return found }
                }
            }
            return nil
        }
        var seen = Set<ObjectIdentifier>()
        guard let window else { return nil }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows) + [window]
        for child in windows.map({ $0 as Any }) + window.subviews.map({ $0 as Any }) {
            if let found = find(child, depth: 0, seen: &seen) { return found }
        }
        return nil
    }

    func press(_ element: NSObject) -> Bool {
        for name in ["accessibilityActivate", "accessibilityPerformPress"] {
            let selector = NSSelectorFromString(name)
            guard element.responds(to: selector), let implementation = element.method(for: selector) else { continue }
            typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
            if unsafeBitCast(implementation, to: Press.self)(element, selector).boolValue { return true }
        }
        return false
    }

    func capture(to url: URL) throws {
        let window = try #require(self.window)
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let data = try #require(image.pngData())
        try data.write(to: url, options: .atomic)
    }

    func until<Result>(_ description: String, _ condition: @MainActor () async -> Result?) async throws -> Result {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let result = await condition() { return result }
            try await Task.sleep(for: .milliseconds(40))
        }
        let result = await condition()
        return try #require(result, "Timed out waiting for \(description).")
    }
}
#endif
