#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import OpenCodeKit

/// The server doesn't answer at all here. The card still has to come up, and a tap has to lead to it.
private final class SilentWire: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

@MainActor @Suite(.serialized)
struct OCApprovalRevealIOSTests {
    struct Look: Sendable, CustomTestStringConvertible {
        let name: String
        var dark = false
        var large = false
        var still = false
        var testDescription: String { name }
    }

    @Test(arguments: [Look(name: "light"), Look(name: "dark", dark: true), Look(name: "large-text", large: true)])
    func openingTheAppShowsTheApprovalWithinASecond(_ look: Look) async throws {
        let stage = try Stage(look)
        defer { stage.close() }
        try await Task.sleep(for: .seconds(1))
        let start = ContinuousClock.now
        stage.workspace.show([try #require(OCPendingApproval(Self.alert()))])
        try await stage.until("the card", within: .seconds(1)) { stage.cardIsOnScreen }
        print("The card was on screen after \(ContinuousClock.now - start) without any answer from the server.")
        try await Task.sleep(for: .seconds(1.5))
        try stage.capture("open-\(look.name)")
    }

    @Test(arguments: [Look(name: "light"), Look(name: "dark", dark: true)])
    func aShortenedAlertAndASettledRequestSaySo(_ look: Look) async throws {
        let stage = try Stage(look)
        defer { stage.close() }
        stage.workspace.show([try #require(OCPendingApproval(Self.alert(shortened: true), tapped: true))])
        try await stage.until("the card") { stage.cardIsOnScreen }
        try await Task.sleep(for: .seconds(1))
        try stage.capture("shortened-\(look.name)")
        stage.workspace.settleApproval("ses_helper", requestID: "per_ask")
        stage.workspace.addSettledReceipt(subject: "npm test", place: "ses_channel", after: stage.thread.timelineRows.last?.id)
        try await stage.until("the card to go") { !stage.cardIsOnScreen }
        try await Task.sleep(for: .seconds(1))
        try stage.capture("settled-\(look.name)")
    }

    /// The reader was far up in the conversation when they left. A tap leads to the card, and it stays there.
    @Test(arguments: [Look(name: "moving"), Look(name: "still", still: true)])
    func aTapLeadsToItsCardFromAnEarlierPlaceAndStaysThere(_ look: Look) async throws {
        let stage = try Stage(look) {
            $0.readingPlace = .init(lines: [.init(row: "reply_20", offset: 40, height: 400)], width: 402)
        }
        defer { stage.close() }
        try await Task.sleep(for: .seconds(1))
        #expect(!stage.cardIsOnScreen)
        let approval = try #require(OCPendingApproval(Self.alert(), tapped: true))
        stage.workspace.show([approval])
        OCNotificationDelegate.point(at: approval.request, api: stage.workspace.api)
        try await stage.until("the card after a tap", within: .seconds(3)) { stage.cardIsOnScreen }
        try await stage.until("the tap to be done") {
            OCNotificationDelegate.decisionHint(api: stage.workspace.api, conversationID: "ses_channel") == nil
        }
        // History and layout can still move. The old place must not win.
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(250))
            #expect(stage.cardIsOnScreen)
        }
        try stage.capture("tapped-\(look.name)")
    }

    static func alert(shortened: Bool = false) -> OCPushMessage {
        var data: OCValue = ["requestID": "per_ask", "replySessionID": "ses_helper", "action": "shell",
                             "resources": ["npm test -- --run checkout"], "save": ["npm test *"]]
        if shortened { data["truncated"] = true }
        return OCPushMessage(version: 1, type: "permission", id: "per_ask", sessionID: "ses_channel", directory: "/fixture",
                             time: .now, ids: [], title: "Channel", body: "Needs permission: shell", attention: true, data: data)
    }

    @MainActor private final class Stage {
        let app = OpenCodeApplication()
        let workspace: OCWorkspace
        let thread: OCThread
        private let window: UIWindow

        init(_ look: Look, prepare: (OCThread) -> Void = { _ in }) throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SilentWire.self]
            let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                                transport: URLSession(configuration: configuration))
            workspace = OCWorkspace(api: api, profile: "approval-reveal-" + UUID().uuidString)
            let channel = try OCSession(raw: ["id": "ses_channel", "title": "Online shop", "location": ["directory": "/fixture"]])
            let helper = try OCSession(raw: ["id": "ses_helper", "parentID": "ses_channel", "title": "Test the checkout",
                                             "location": ["directory": "/fixture/helper"]])
            workspace.sessions = [channel]
            workspace.select(channel)
            thread = try #require(workspace.thread)
            thread.childSessions = [helper]
            thread.rows = try (1...60).map { index in
                try OCMessage(raw: [
                    "id": .string("reply_\(index)"), "type": "assistant", "finish": "stop",
                    "time": ["created": .number(Decimal(index)), "completed": .number(Decimal(index))],
                    "content": [["type": "text", "text": .string("Step \(index) is done. The checkout now keeps what was in the basket when somebody signs in, and the totals are the same on every page.\n\nThe next step checks the delivery costs.")]]])
            }
            thread.loaded = true
            thread.connected = true
            prepare(thread)
            app.workspace = workspace
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = scene.screen.bounds
            window.overrideUserInterfaceStyle = look.dark ? .dark : .light
            window.windowLevel = .init(rawValue: UIWindow.Level.normal.rawValue + 1)
            window.rootViewController = UIHostingController(rootView: OCChat(
                app: app, workspace: workspace, thread: thread, showMenu: true, toggleSidebar: {},
                editorFocused: .constant(false), isVisible: true)
                .environment(\.scenePhase, .active)
                .environment(\.duetPalette, DuetPalette.resolved(for: look.dark ? .dark : .light))
                .environment(\._accessibilityReduceMotion, look.still)
                .environment(\.accessibilityEnabled, true)
                .dynamicTypeSize(look.large ? .accessibility2 : .large))
            window.makeKeyAndVisible()
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            workspace.deactivate()
            workspace.api.transport.retire()
        }

        func until(_ what: String, within limit: Duration = .seconds(5), _ done: () -> Bool) async throws {
            let start = ContinuousClock.now
            while !done() {
                guard ContinuousClock.now - start < limit else {
                    try? capture("failed-" + what.replacing(" ", with: "-"))
                    throw OCError("Waited in vain for " + what)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        /// The first answer counts, because the card is there to be answered.
        var cardIsOnScreen: Bool {
            guard let frame = element("opencode.permission.once")?.accessibilityFrame, !frame.isEmpty else { return false }
            return window.bounds.contains(CGPoint(x: frame.midX, y: frame.midY))
        }

        func capture(_ name: String) throws {
            let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "approval-pictures", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try #require(image.pngData()).write(to: folder.appending(path: name + ".png"))
        }

        private func element(_ identifier: String) -> NSObject? {
            func find(_ object: NSObject, _ depth: Int) -> NSObject? {
                guard depth < 60 else { return nil }
                if (object as? any UIAccessibilityIdentification)?.accessibilityIdentifier == identifier { return object }
                let selector = NSSelectorFromString("accessibilityIdentifier")
                if object.responds(to: selector),
                   object.perform(selector)?.takeUnretainedValue() as? String == identifier { return object }
                var elements = (object.accessibilityElements ?? []).compactMap { $0 as? NSObject }
                let count = elements.isEmpty ? object.accessibilityElementCount() : 0
                if count > 0, count < 1_000 {
                    elements = (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
                }
                let views = (object as? UIView)?.subviews ?? []
                for child in elements + views { if let found = find(child, depth + 1) { return found } }
                return nil
            }
            return find(window, 0)
        }
    }
}
#endif