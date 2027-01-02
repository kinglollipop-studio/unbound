#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@Suite(.serialized) @MainActor
struct OCChatTaskPillLayoutTests {
    enum ChatStatus: CaseIterable, Sendable {
        case step, working, updating, none

        var size: CGSize {
            switch self {
            case .step: CGSize(width: 951, height: 669)
            case .working, .none: CGSize(width: 390, height: 844)
            case .updating: CGSize(width: 540, height: 420)
            }
        }

        var floatingID: String? {
            switch self {
            case .step, .working: "chat.pin"
            case .updating: "conversation.updating"
            case .none: nil
            }
        }
    }

    @Test(arguments: ChatStatus.allCases)
    func floatingStatusGivesWayToAnInlineQuestion(_ status: ChatStatus) async throws {
        _ = NSApplication.shared
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldChatRequests.self]
        let transport = URLSession(configuration: config)
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: transport)
        let workspace = OCWorkspace(api: api, profile: "question-overlay-" + UUID().uuidString)
        let conversation = try OCSession(raw: ["id": "ses_overlay", "title": "Release", "location": ["directory": "/fixture"]])
        let worker = try OCSession(raw: ["id": "ses_worker", "title": "Checking the release",
                                         "parentID": "ses_overlay", "location": ["directory": "/fixture"]])
        let thread = OCThread(client: workspace.client, session: conversation, profile: workspace.profile)
        thread.rows = [try OCMessage(raw: ["id": "msg_owner", "type": "user", "text": "Review the release."])]
        try #require(thread.hasReadableHistory)
        if status == .step {
            let todos: [OCValue] = (1...6).map { index in
                ["content": .string("Check item \(index)"),
                 "status": .string(index < 3 ? "completed" : index == 3 ? "in_progress" : "pending")]
            }
            thread.rows.append(try OCMessage(raw: ["id": "msg_step", "type": "assistant", "content": [
                ["type": "tool", "id": "tool_step", "name": "todowrite",
                 "state": ["status": "completed", "input": ["todos": .array(todos)]]]
            ]]))
            thread.active = [thread.id]
        }
        thread.loaded = status != .updating
        thread.connected = true
        workspace.thread = thread
        workspace.isOnline = true
        workspace.taskDirectory = OCTaskDirectory(sessions: status == .working ? [conversation, worker] : [conversation],
                                                  active: status == .working ? [worker.id] : [])
        let app = OpenCodeApplication()
        app.workspace = workspace

        let host = NSHostingView(rootView: OCChat(app: app, workspace: workspace, thread: thread, showMenu: false,
                                                 toggleSidebar: {}, editorFocused: .constant(false))
            .environment(\.accessibilityEnabled, true)
            .environment(\.scenePhase, .active)
            .dynamicTypeSize(status == .working ? .accessibility3 : .large))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: status.size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
            thread.deactivate()
            workspace.deactivate()
        }

        func node(_ id: String) -> AnyObject? {
            elements(in: window).first { $0.accessibilityIdentifier?() == id }
        }
        // Use the real scroll document as a layout witness. This headless host exposes
        // the floating controls directly but does not publish AX children for its transcript.
        func documentHeight(in view: NSView) -> CGFloat? {
            if let scroll = view as? NSScrollView, scroll.frame.height > 200 {
                return scroll.documentView?.frame.height
            }
            return view.subviews.lazy.compactMap { documentHeight(in: $0) }.first
        }
        func waitFor(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            return false
        }

        if let floatingID = status.floatingID {
            try #require(await waitFor { node(floatingID) != nil }, "The fixture must show this status without a question.")
            if status == .step || status == .working {
                let button = try #require(node(floatingID))
                let label = status == .step ? "Step 3 of 6" : "Checking the release"
                #expect(button.accessibilityRole?() == .button)
                #expect(button.accessibilityLabel?()?.contains(label) == true)
                let frame = try #require(button.accessibilityFrame?())
                #expect(frame.height > 0)
            }
        } else {
            try #require(await waitFor { node("conversation.project") != nil })
        }
        try #require(await waitFor { documentHeight(in: host) != nil })
        let before = try #require(documentHeight(in: host))
        thread.forms = [[
            "id": "form_overlay", "sessionID": .string(thread.id), "title": "Questions",
            "metadata": ["kind": "question"], "state": ["status": "pending"],
            "fields": [["key": "q0", "type": "string", "title": "Release",
                        "description": "Which release do we use?", "required": true, "custom": true,
                        "options": [["value": "a", "label": "Use release A"], ["value": "b", "label": "Use release B"]]]]
        ]]
        try #require(await waitFor { (documentHeight(in: host) ?? 0) > before + 80 },
                     "The two-choice question must be laid out in the actual transcript.")
        #expect(try await waitFor { node("chat.pin") == nil }, "A floating task pill must give way to the question.")
        #expect(try await waitFor { node("conversation.updating") == nil }, "The floating reconnect label must give way too.")
        #expect(node("conversation.project") != nil)

        thread.forms = []
        try #require(await waitFor { abs((documentHeight(in: host) ?? 0) - before) < 2 })
        if let floatingID = status.floatingID {
            #expect(try await waitFor { node(floatingID) != nil }, "The status returns when the question leaves.")
        } else {
            #expect(node("chat.pin") == nil)
            #expect(node("conversation.updating") == nil)
        }
    }

    @Test func aLoadedInspectionDisclosureClearsTheFloatingPillEvenWithoutAReply() throws {
        let row = try OCMessage(raw: ["id": "inspection", "type": "assistant", "finish": "tool-calls", "content": [
            ["type": "tool", "id": "open-picture", "name": "read", "state": [
                "status": "completed", "content": [
                    ["type": "file", "mime": "image/png", "name": "sample.png", "uri": "data:image/png;base64,AA=="],
                ],
            ]],
        ]])
        #expect(!row.isReadableHistoryAnchor && OCConversationRows.hasInspection(row))
        #expect(OCTaskPill.HistoryClearance.needed(replyingToTask: false, readable: false, showsEarlier: false,
                                                  loaded: true, messages: [row]))
        #expect(!OCTaskPill.HistoryClearance.needed(replyingToTask: false, readable: false, showsEarlier: false,
                                                   loaded: false, messages: [row]))
        #expect(!OCTaskPill.HistoryClearance.needed(replyingToTask: true, readable: false, showsEarlier: false,
                                                   loaded: true, messages: [row]))
    }

    @Test(arguments: [0, 14, 39], [false, true])
    func aWorkingPillLeavesTheMessageInPlace(anchor: Int, largeText: Bool) async throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: "pill-fixture-" + UUID().uuidString)
        let conversation = try OCSession(raw: ["id": "ses_chat", "title": "Release", "location": ["directory": "/fixture"]])
        let tasks = try (1...3).map { index in
            try OCSession(raw: ["id": .string("ses_task_\(index)"), "parentID": "ses_chat",
                               "title": "Check the release notes and the upgrade guide",
                               "location": ["directory": "/fixture"]])
        }
        let thread = OCThread(client: workspace.client, session: conversation, profile: workspace.profile)
        let app = OpenCodeApplication()
        workspace.thread = thread
        workspace.isOnline = true
        workspace.taskDirectory = OCTaskDirectory(sessions: [conversation], active: [])
        app.workspace = workspace

        let frames = Frames()
        let titleOnly = Frames()
        func screen(_ frames: Frames, showsTasks: Bool) -> some View {
            Transcript(app: app, thread: thread, anchor: anchor, showsTasks: showsTasks, frames: frames)
                .id(showsTasks)
                .dynamicTypeSize(largeText ? .accessibility5 : .large)
                .environment(\.accessibilityEnabled, true)
        }
        // A title-only header models the unmodified idle chat, before a pill takes layout space.
        let host = NSHostingView(rootView: screen(titleOnly, showsTasks: false))
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 540, height: 420),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer {
            window.close()
            workspace.deactivate()
        }

        func settle() async throws {
            for _ in 0..<12 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        try await settle()
        let fullViewport = try #require(titleOnly.viewport)
        host.rootView = screen(frames, showsTasks: true)
        try await settle()
        try #require(frames.atAnchor)
        #expect(frames.viewport == fullViewport)
        let idle = try #require(frames.message)
        let idleHeader = try #require(frames.header)
        try #require(idle.midY > idleHeader && idle.maxY <= 420)
        #expect(pill(in: window) == nil)

        workspace.taskDirectory = OCTaskDirectory(sessions: [conversation] + tasks, active: Set(tasks.map(\.id)))
        try await settle()
        let working = try #require(frames.message)
        #expect(abs(working.midY - idle.midY) < 1)
        #expect(frames.header == idleHeader)
        let headerControls = controls(in: window)
        #expect(headerControls.map(\.id) == ["conversation.project", "chat.pin"])
        let control = try #require(headerControls.first { $0.id == "chat.pin" }?.node)
        #expect(control.accessibilityRole?() == .button)
        #expect((control as? NSObject)?.responds(to: NSSelectorFromString("accessibilityPerformPress")) == true)
        let bounds = try #require(control.accessibilityFrame?())
        let content = window.contentRect(forFrameRect: window.frame)
        let headerBottom = content.maxY - (try #require(frames.header))
        #expect(bounds.height > 0)
        // Accessibility can report the 34-point face inside the 44-point touch target.
        let gap = headerBottom - bounds.maxY
        #expect((-1...10).contains(gap))
        #expect(frames.viewport == fullViewport)
        if anchor == 0 { #expect(working.minY >= content.maxY - bounds.minY - 1) }

        workspace.taskDirectory = OCTaskDirectory(sessions: [conversation], active: [])
        try await settle()
        let finished = try #require(frames.message)
        #expect(abs(finished.midY - working.midY) < 1)
        #expect(frames.header == idleHeader)
        #expect(pill(in: window) == nil)
    }

    private func pill(in window: NSWindow) -> AnyObject? {
        controls(in: window).first { $0.id == "chat.pin" }?.node
    }

    /// An alert's approval is here before the server is.
    @Test func whatNeedsYouShowsWhileOffline() async throws {
        _ = NSApplication.shared
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldChatRequests.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: config))
        let workspace = OCWorkspace(api: api, profile: "offline-needs-" + UUID().uuidString)
        let main = try OCSession(raw: ["id": "ses_main", "title": "Everything", "location": ["directory": "/fixture"],
                                       "metadata": ["unbound.sidebar": ["primary": true]]])
        let thread = OCThread(client: workspace.client, session: main, profile: workspace.profile)
        workspace.sessions = [main]
        workspace.thread = thread
        let request = OCPushRequest(conversationID: main.id, sessionID: main.id, requestID: "per_ask", kind: .permission)
        let approval = OCPendingApproval(request: request, raw: [
            "id": "per_ask", "sessionID": "ses_main", "action": "shell", "resources": ["npm test"], "save": ["npm test *"]
        ])
        workspace.pendingApprovals[approval.id] = approval
        let app = OpenCodeApplication()
        app.workspace = workspace
        #expect(!workspace.isOnline)
        let host = NSHostingView(rootView: VStack {
            OCTaskPill(app: app, thread: thread, step: nil, wide: false)
            OCChatTasks(app: app, thread: thread, wide: false, needsYou: true, open: { _ in }, openChat: { _ in })
        }.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 500, height: 800),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
            thread.deactivate()
            workspace.deactivate()
        }
        var pill: String?, list = false
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let found = elements(in: window)
            pill = found.first { $0.accessibilityIdentifier?() == "chat.pin" }?.accessibilityLabel?()
            list = found.contains { $0.accessibilityIdentifier?() == "needs.list" }
            try await Task.sleep(for: .milliseconds(20))
        } while (pill == nil || !list) && ContinuousClock.now < deadline
        #expect(pill?.contains("1 needs you") == true)
        #expect(list)
    }

    private func elements(in window: NSWindow) -> [AnyObject] {
        // SwiftUI accessibility elements expose selectors without adopting NSAccessibilityProtocol.
        var nodes: [Any] = [window]
        var seen = Set<ObjectIdentifier>()
        var found: [AnyObject] = []
        while let candidate = nodes.popLast() {
            let node = candidate as AnyObject
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            found.append(node)
            if let children = node.accessibilityChildren?() { nodes.append(contentsOf: children.reversed()) }
        }
        return found
    }

    private func controls(in window: NSWindow) -> [(id: String, node: AnyObject)] {
        var seen = Set<String>()
        return elements(in: window).compactMap { node in
            guard let id = node.accessibilityIdentifier?(), id == "conversation.project" || id == "chat.pin",
                  seen.insert(id).inserted else { return nil }
            return (id, node)
        }
    }

    /// Keep the supplied chat snapshot on screen; never make an external request.
    private final class HeldChatRequests: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {}
        override func stopLoading() {}
    }

    private final class Frames {
        var header: CGFloat?
        var viewport: CGFloat?
        var message: CGRect?
        var atAnchor = false
    }

    private struct Transcript: View {
        let app: OpenCodeApplication
        let thread: OCThread
        let anchor: Int
        let showsTasks: Bool
        let frames: Frames

        var body: some View {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0..<40) { index in
                            Text("Message \(index)").frame(height: 46)
                                .id(index)
                                .background {
                                    if index == anchor {
                                        Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) }
                                            action: { frames.message = $0 }
                                    }
                                }
                        }
                    }
                    .modifier(OCTaskPill.HistoryClearance(enabled: showsTasks))
                    .frame(maxWidth: .infinity)
                }
                .onScrollGeometryChange(for: CGFloat.self) {
                    OCTranscriptPosition($0).viewport
                } action: { _, height in frames.viewport = height }
                .modifier(OCChatTopBar(app: app, thread: thread, showMenu: false, showsTasks: showsTasks,
                                       toggleSidebar: {}, headerHeightChanged: { frames.header = $0 }))
                .task {
                    try? await Task.sleep(for: .milliseconds(50))
                    if anchor != 0 { scroll.scrollTo(anchor, anchor: anchor == 39 ? .bottom : .center) }
                    frames.atAnchor = true
                }
            }
        }
    }
}
#endif
