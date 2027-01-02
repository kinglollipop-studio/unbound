#if os(iOS)
import SwiftUI
import Testing
import UIKit
import Vision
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
    func openingTheAppShowsTheApprovalAtOnce(_ look: Look) async throws {
        let stage = try Stage(look)
        defer { stage.close() }
        // The first chat on a simulator that just started can take a while to draw.
        try await stage.until("the chat", within: .seconds(10)) { $0.contains { $0.contains("Step 60") } }
        stage.workspace.show([try #require(OCPendingApproval(Self.alert()))])
        // A shared Mac needs a moment for every picture, most of all of an iPad's larger screen.
        let time = try await stage.until("the card", within: .seconds(3)) { stage.cardIsOn($0) }
        print("The card was on screen after \(time) without any answer from the server, \(look.name), \(stage.pace).")
        #expect(time < .seconds(2))
        try await Task.sleep(for: .seconds(1.5))
        try stage.capture("open-\(look.name)")
    }

    @Test(arguments: [Look(name: "light"), Look(name: "dark", dark: true)])
    func aShortenedAlertAndASettledRequestSaySo(_ look: Look) async throws {
        let stage = try Stage(look)
        defer { stage.close() }
        stage.workspace.show([try #require(OCPendingApproval(Self.alert(shortened: true), tapped: true))])
        try await stage.until("the card") { stage.cardIsOn($0) }
        try await Task.sleep(for: .seconds(1))
        try stage.capture("shortened-\(look.name)")
        stage.workspace.settleApproval("ses_helper", requestID: "per_ask")
        stage.workspace.addSettledReceipt(subject: "npm test", place: "ses_channel", after: stage.thread.timelineRows.last?.id)
        try await stage.until("the card to go") { !stage.cardIsOn($0) }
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
        #expect(try await !stage.cardIsOn(stage.words()))
        let approval = try #require(OCPendingApproval(Self.alert(), tapped: true))
        stage.workspace.show([approval])
        OCNotificationDelegate.point(at: approval.request, api: stage.workspace.api)
        let time = try await stage.until("the card after a tap", within: .seconds(3)) { stage.cardIsOn($0) }
        print("The card was on screen after \(time) from a tap, \(look.name).")
        #expect(OCNotificationDelegate.decisionHint(api: stage.workspace.api, conversationID: "ses_channel") == nil)
        // History and layout can still move. The old place must not win.
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(750))
            #expect(try await stage.cardIsOn(stage.words()))
        }
        try stage.capture("tapped-\(look.name)")
    }

    @Test func aCardAlreadyOnScreenDoesNotMoveTheReaderAfterASwipe() async throws {
        let stage = try Stage(Look(name: "reader-moved"))
        defer { stage.close() }
        let request = try #require(OCPendingApproval(Self.alert(), tapped: true)).request
        let api = stage.workspace.api
        OCNotificationDelegate.point(at: request, api: api)
        let hint = try #require(OCNotificationDelegate.decisionHint(api: api, conversationID: request.conversationID))
        let moved = hint.receivedAt.addingTimeInterval(0.1)
        var revealed = false
        stage.mount(Color.clear.modifier(OCRevealNotificationDecision(
            hint: hint, cards: [request.anchor], shown: [request.requestID], client: stage.thread.client,
            connection: 0, refresh: 0, timeout: 1, stillHere: { true }, moved: { moved },
            decisionRevision: { 0 }, decisionChanged: { _, _ in false },
            refreshCards: { _, _, _ in false }, reveal: { _ in
                revealed = true
                return true
            })))
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while OCNotificationDelegate.decisionHint(api: api, conversationID: request.conversationID) != nil,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(OCNotificationDelegate.decisionHint(api: api, conversationID: request.conversationID) == nil)
        #expect(!revealed)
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
        private let large: Bool
        /// When each picture of the last wait was taken.
        private(set) var pace = ""

        init(_ look: Look, prepare: (OCThread) -> Void = { _ in }) throws {
            large = look.large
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
                .dynamicTypeSize(look.large ? .accessibility2 : .large))
            window.makeKeyAndVisible()
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            workspace.deactivate()
            workspace.api.transport.retire()
        }

        func mount(_ view: some View) {
            window.rootViewController = UIHostingController(rootView: view)
        }

        /// How long it took, up to the moment that the first matching picture was taken. Reading a picture takes
        /// far longer than taking it, so that comes afterwards. What came up also has to stay.
        @discardableResult
        func until(_ what: String, within limit: Duration = .seconds(5), _ done: ([String]) -> Bool) async throws -> Duration {
            let start = ContinuousClock.now
            var taken: [(time: Duration, picture: UIImage)] = []
            repeat {
                let image = picture()
                taken.append((ContinuousClock.now - start, image))
                try await Task.sleep(for: limit / 10)
            } while ContinuousClock.now - start < limit
            pace = "pictures at " + taken.map { $0.time.formatted(.units(allowed: [.milliseconds])) }.joined(separator: ", ")
            guard let last = taken.last, try await done(words(in: last.picture)) else {
                try? capture("failed-" + what.replacing(" ", with: "-"))
                throw OCError("Waited in vain for " + what)
            }
            var (early, late) = (-1, taken.count - 1)
            while late - early > 1 {
                let middle = (early + late) / 2
                if try await done(words(in: taken[middle].picture)) { late = middle } else { early = middle }
            }
            return taken[late].time
        }

        /// The first answer counts, because the card is there to be answered. With large text it can be further down.
        func cardIsOn(_ words: [String]) -> Bool {
            words.contains { $0.contains(large ? "Run a command" : "Allow once") }
        }

        /// What can be read on the screen now.
        func words(in image: UIImage? = nil) async throws -> [String] {
            let picture = try #require((image ?? picture()).pngData())
            return try await Task.detached {
                let request = VNRecognizeTextRequest()
                request.usesLanguageCorrection = false
                try VNImageRequestHandler(data: picture).perform([request])
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            }.value
        }

        private func picture() -> UIImage {
            UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
        }

        func capture(_ name: String) throws {
            let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "approval-pictures", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(picture().pngData()).write(to: folder.appending(path: name + ".png"))
        }
    }
}
#endif
