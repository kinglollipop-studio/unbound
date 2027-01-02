#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

/// A button that stands for the conversation leaves what is open over or beside it.
@MainActor @Suite(.serialized)
struct OCChatConversationButtonTests {
    enum Layout: String, CaseIterable, CustomTestStringConvertible {
        case foldedPhone, unfoldedPhone, iPad, mac
        var testDescription: String { rawValue }
        var hasSideRoom: Bool { self != .foldedPhone }
        var hasPaneRoom: Bool { self == .iPad || self == .mac }
        var split: Bool { self == .iPad || self == .mac }
        var room: OCWindowRoom { .init(hasSideRoom: hasSideRoom, hasPaneRoom: hasPaneRoom, split: split) }
    }

    private let app = OpenCodeApplication()
    private let profile: String
    private let workspace: OCWorkspace
    private let main: OCSession
    private let other: OCSession
    private let task: OCTaskRecord
    private let note: OCArtifactItem

    init() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        profile = "conversation-button-" + UUID().uuidString
        workspace = OCWorkspace(api: api, profile: profile)
        main = try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture/alpha"]])
        other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/beta"]])
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_main", "title": "Follow up",
                                        "location": ["directory": "/fixture/alpha"]])
        task = OCTaskRecord(session: child, channel: main, status: .idle, decision: nil)
        workspace.taskDirectory = OCTaskDirectory(sessions: [main, other, child], active: [])
        workspace.select(main)
        app.workspace = workspace
        app.tab = .chat
        note = .init(location: .init(directory: "/Projects/" + profile, title: "Home"),
                     file: .init(path: "Artifacts/Note.md", isDirectory: false))
    }

    private func cleanUp() {
        let comments = OCDraftFile.path(profile: profile, id: "artifact-comments:" + note.pinID)
        try? FileManager.default.removeItem(at: comments)
        try? FileManager.default.removeItem(at: comments.appendingPathExtension("snapshot"))
        try? FileManager.default.removeItem(at: OCArtifactPageState.file(for: note, profile: profile).deletingLastPathComponent())
        workspace.deactivate()
        OCLaunchSnapshot.remove(profile: profile)
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
    }

    @Test(arguments: Layout.allCases)
    func chatButtonLeavesEveryLayoutsOverlaysAndKeepsItsUsualJob(_ layout: Layout) throws {
        defer { cleanUp() }
        let room = layout.room
        let before = app.latestRequests

        // An artifact, a picture or a drawing closed by its comments dock.
        app.open(.artifact(note), room: room)
        app.choose(.chat, room: room)
        #expect(app.windowPresentation(in: room)?.artifact == nil && app.tab == .chat && app.latestRequests == before)

        // Terminal and Connections, whether beside the chat or covering it.
        app.present(.connections, room: room)
        #expect(app.windowPresentation(in: room)?.pane == .connections)
        app.choose(.chat, room: room)
        #expect(app.windowPresentation(in: room)?.pane == nil && app.tab == .chat && app.latestRequests == before)

        // An open task returns to its main conversation.
        workspace.openTask(task, fromBoard: true)
        #expect(workspace.taskVisit != nil && workspace.activeID == task.session.id)
        app.choose(.chat, room: room)
        #expect(workspace.taskVisit == nil && workspace.activeID == main.id)
        #expect(app.tab == .chat && app.latestRequests == before)

        // The same button on an open chat still goes to its newest message.
        app.choose(.chat, room: room)
        #expect(app.latestRequests == before + 1)

        // A tasks panel or page gives way to the chat without jumping to the newest message.
        app.openTasks(room: room)
        app.taskPage = task.session.id
        app.choose(.chat, room: room)
        #expect(app.tab == .chat && app.taskPage == nil && app.latestRequests == before + 1)
    }

    @Test func theSameArtifactCoversOnlyTheCompactWindowsChat() throws {
        defer { cleanUp() }
        app.server.learn.finish()
        let wide = UUID(), compact = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true), for: wide)
        app.updateWindowRoom(.init(), for: compact)
        let wideRoom = app.windowRoom(in: wide)
        let compactRoom = app.windowRoom(in: compact)
        app.open(.artifact(note), room: wideRoom)
        app.open(.artifact(note), room: compactRoom)
        let thread = try #require(workspace.thread)

        #expect(!app.coversChat(in: wideRoom))
        #expect(app.coversChat(in: compactRoom))
        app.chooseChannelPill(in: thread, split: true, room: wideRoom)
        #expect(app.sheet == .channel && app.windowPresentation(in: wideRoom)?.artifact != nil)
        app.dismissPanel()
        app.chooseChannelPill(in: thread, split: false, room: compactRoom)
        #expect(app.sheet == nil && app.windowPresentation(in: compactRoom)?.artifact == nil)
        #expect(app.windowPresentation(in: wideRoom)?.artifact != nil)
    }

    @Test func chatButtonKeepsAnArtifactWhileAnotherPlaceOpens() throws {
        defer { cleanUp() }
        let room = OCWindowRoom(hasSideRoom: true)
        app.open(.artifact(note), room: room)
        let before = app.latestRequests

        // Artifacts and Computer stay beside the artifact, as they did before.
        app.choose(.make, room: room)
        #expect(app.tab == .make && app.windowPresentation(in: room)?.artifact != nil)
        app.choose(.chat, room: room)
        #expect(app.tab == .chat && app.windowPresentation(in: room)?.artifact != nil && app.latestRequests == before)

        // The next tap on the chat itself leaves the artifact.
        app.choose(.chat, room: room)
        #expect(app.windowPresentation(in: room)?.artifact == nil && app.latestRequests == before)

        // Tasks still take an artifact's place.
        app.open(.artifact(note), room: room)
        app.choose(.tasks, room: room)
        #expect(app.tab == .tasks && app.windowPresentation(in: room)?.artifact == nil)
    }

    @Test func chatButtonLeavesATaskOriginsArtifactAndPane() throws {
        defer { cleanUp() }
        let room = OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true)
        let before = app.latestRequests

        // Opening an artifact from a task leaves the Tasks tab active.
        app.openTasks(room: room)
        app.open(.artifact(note), room: room)
        #expect(app.tab == .tasks && app.windowPresentation(in: room)?.artifact != nil)
        app.choose(.chat, room: room)
        #expect(app.tab == .chat && app.windowPresentation(in: room)?.artifact == nil && app.latestRequests == before)

        // The selected sidebar row takes the same route.
        app.openTasks(room: room)
        app.open(.artifact(note), room: room)
        app.chooseSession(main, in: workspace, openingSettings: false, keepsTasksOpen: false, split: true, room: room)
        #expect(app.tab == .chat && app.windowPresentation(in: room)?.artifact == nil && app.latestRequests == before)

        // A pane left on the Tasks tab is closed too.
        app.openTasks(room: room)
        app.present(.connections, room: room)
        app.tab = .tasks
        #expect(app.windowPresentation(in: room)?.pane == .connections && app.tab == .tasks)
        #expect(app.returnToConversation(in: room))
        #expect(app.windowPresentation(in: room)?.pane == nil && app.sheet == nil && app.tab == .chat && app.latestRequests == before)
    }

    @Test(arguments: Layout.allCases)
    func thePillOpensSettingsBesideTheChatAndReturnsWhenCovered(_ layout: Layout) throws {
        defer { cleanUp() }
        let thread = try #require(workspace.thread)
        let room = layout.room
        let before = app.latestRequests

        // Beside the chat, the pill keeps its own job: settings open in one tap.
        app.open(.artifact(note), room: room)
        app.chooseChannelPill(in: thread, split: layout.split, room: room)
        if layout.hasSideRoom {
            #expect(app.sheet == .channel && app.windowPresentation(in: room)?.artifact != nil && app.tab == .chat)
            app.dismissPanel()
            // A filled-window artifact covers the chat, so it is left first.
            app.windowPresentation(in: room)?.artifact?.expanded = true
            app.chooseChannelPill(in: thread, split: layout.split, room: room)
            #expect(app.windowPresentation(in: room)?.artifact == nil && app.sheet == nil && app.tab == .chat && app.latestRequests == before)
        } else {
            #expect(app.windowPresentation(in: room)?.artifact == nil && app.sheet == nil && app.tab == .chat && app.latestRequests == before)
        }

        // A pane beside the chat leaves its settings to the pill; a pane covering it goes first.
        app.present(.connections, room: room)
        app.chooseChannelPill(in: thread, split: layout.split, room: room)
        if layout.hasPaneRoom {
            #expect(app.windowPresentation(in: room)?.pane == .connections && app.sheet == .channel)
            app.dismissPanel()
            app.windowPresentation(in: room)?.paneExpanded = true
            app.chooseChannelPill(in: thread, split: layout.split, room: room)
            #expect(app.windowPresentation(in: room)?.pane == nil && app.sheet == nil && app.tab == .chat)
        } else {
            #expect(app.windowPresentation(in: room)?.pane == nil && app.sheet == nil && app.tab == .chat && app.latestRequests == before)
        }

        // Tasks beside the chat leave settings to the pill; tasks in its place go first.
        app.openTasks(room: room)
        app.chooseChannelPill(in: thread, split: layout.split, room: room)
        if layout.split {
            #expect(app.tab == .tasks && app.sheet == .channel)
            app.dismissPanel()
        } else {
            #expect(app.tab == .chat && app.sheet == nil && app.latestRequests == before)
        }
        app.tab = .chat

        // A task beside the chat leaves settings to the pill; a task covering it goes first.
        workspace.openTask(task, fromBoard: true)
        app.chooseChannelPill(in: thread, split: layout.split, room: room)
        if layout.hasSideRoom {
            #expect(app.sheet == .channel && workspace.taskVisit != nil)
            app.dismissPanel()
            app.chooseChannelPill(in: thread, split: layout.split, room: .init(split: layout.split))
            #expect(workspace.taskVisit == nil && workspace.activeID == main.id && app.sheet == nil && app.tab == .chat)
        } else {
            #expect(workspace.taskVisit == nil && workspace.activeID == main.id && app.sheet == nil && app.tab == .chat)
        }

        // Another place covers the conversation and goes back first.
        app.choose(.make, room: room)
        app.chooseChannelPill(in: thread, split: layout.split, room: room)
        #expect(app.tab == .chat && app.sheet == nil && app.latestRequests == before)

        // With nothing open, the pill still opens the conversation's settings.
        app.chooseChannelPill(in: thread, split: layout.split, room: room)
        #expect(app.sheet == .channel)
        app.dismissPanel()
        #expect(!app.returnToConversation(in: room))
    }

    @Test func selectingTheConversationAlreadyOpenLeavesItsOverlays() throws {
        defer { cleanUp() }
        let room = OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true)
        let before = app.latestRequests

        app.open(.artifact(note), room: room)
        app.chooseSession(main, in: workspace, openingSettings: false, keepsTasksOpen: false, split: true, room: room)
        #expect(app.windowPresentation(in: room)?.artifact == nil && app.tab == .chat && app.latestRequests == before)

        app.present(.connections, room: room)
        app.chooseSession(main, in: workspace, openingSettings: false, keepsTasksOpen: false, split: true, room: room)
        #expect(app.windowPresentation(in: room)?.pane == nil && app.tab == .chat && app.latestRequests == before)

        app.open(.artifact(note), room: room)
        app.openTasks(room: room)
        app.chooseSession(main, in: workspace, openingSettings: false, keepsTasksOpen: true, split: true, room: room)
        #expect(app.windowPresentation(in: room)?.artifact == nil && app.tab == .chat && app.taskPage == nil && app.latestRequests == before)

        // Opening settings from the row keeps its own action.
        app.chooseSession(main, in: workspace, openingSettings: true, keepsTasksOpen: false, split: true, room: room)
        #expect(app.sheet == .channel)
        app.dismissPanel()

        // Choosing a different conversation still switches to it.
        workspace.select(main)
        app.chooseSession(other, in: workspace, openingSettings: false, keepsTasksOpen: false, split: true, room: room)
        #expect(workspace.activeID == other.id)
        workspace.select(main)
    }

    @Test func returningKeepsDraftCommentPageStateDictationAndRunningWork() async throws {
        defer { cleanUp() }
        let thread = try #require(workspace.thread)
        let recorder = StubDictationRecorder()
        thread.composer.text = "Half a thought"
        workspace.active = [main.id]
        await startDictation(in: thread, recorder: recorder)

        let part = OCArtifactPart(kind: .heading, quote: "Costs", path: "index.html", anchor: "h2:0")
        let comments = OCArtifactComments.open(note, profile: profile)
        comments.choose(part)
        comments.text = "Say what it is for"
        let state = OCArtifactPageState.open(note, profile: profile)
        let saved = await savePageState(state, json: #"{"note":"typed in artifact"}"#)
        #expect(saved)
        let stateFile = OCArtifactPageState.file(for: note, profile: profile)

        app.open(.artifact(note))
        #expect(app.windowPresentation(in: nil)?.artifact != nil)
        app.choose(.chat, room: .init())
        #expect(app.windowPresentation(in: nil)?.artifact == nil)

        #expect(thread.composer.text == "Half a thought")
        let reopened = OCArtifactComments(note, profile: profile)
        #expect(reopened.text == "Say what it is for" && reopened.part == part)
        let keptState = OCArtifactPageState(file: stateFile)
        let loaded = await loadPageState(keptState)
        #expect(loaded == #"{"note":"typed in artifact"}"#)
        #expect(thread.dictation.control.phase == .recording && workspace.spokenDraft?.dictation === thread.dictation)
        #expect(workspace.active == [main.id])

        thread.dictation.leave()
        await finishDictation(in: thread, recorder: recorder)
    }

    @Test func theVisiblePillOpensSettingsBesideTheArtifactAndTheChatDockLeavesIt() async throws {
        defer { cleanUp() }
        _ = NSApplication.shared
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let window = NSWindow(contentRect: NSRect(x: -6_000, y: 0, width: 1040, height: 800),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: OCWorkbench(app: app, workspace: workspace))
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        func find(_ id: String) -> AnyObject? {
            var seen = Set<ObjectIdentifier>()
            func look(_ value: Any, depth: Int) -> AnyObject? {
                guard depth < 50 else { return nil }
                let element = value as AnyObject
                guard seen.insert(ObjectIdentifier(element)).inserted else { return nil }
                if element.accessibilityIdentifier?() == id { return element }
                for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                    if let found = look(child, depth: depth + 1) { return found }
                }
                return nil
            }
            return look(window, depth: 0)
        }
        func settle(_ description: String, _ condition: @MainActor () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < end {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Timed out waiting for \(description).")
        }
        func press(_ id: String) async throws {
            try await settle(id) { find(id) != nil }
            let button = try #require(find(id))
            try #require(button.accessibilityPerformPress?() == true)
        }

        app.open(.artifact(note))
        try await press("conversation.project")
        try await settle("the channel settings to open") { app.sheet == .channel }
        #expect(app.windowPresentation(in: nil)?.artifact != nil && app.tab == .chat)
        app.dismissPanel()
        try await settle("the channel settings to close") { app.sheet == nil }
        #expect(app.windowPresentation(in: nil)?.artifact != nil)

        window.setContentSize(NSSize(width: 834, height: 1_194))
        host.frame = NSRect(origin: .zero, size: NSSize(width: 834, height: 1_194))
        let before = app.latestRequests
        app.open(.artifact(note))
        try await press("dock.chat")
        try await settle("the chat dock to close the artifact") { app.windowPresentation(in: nil)?.artifact == nil }
        #expect(app.tab == .chat && app.latestRequests == before)
    }

    @Test func backStillNarrowsThenClosesAndNeverJumpsTheChat() throws {
        defer { cleanUp() }
        let room = OCWindowRoom(hasSideRoom: true)
        app.open(.artifact(note), room: room)
        app.windowPresentation(in: room)?.artifact?.expanded = true
        let before = app.latestRequests
        app.leaveArtifact(in: room)
        #expect(app.windowPresentation(in: room)?.artifact != nil && app.windowPresentation(in: room)?.artifact?.expanded == false && app.latestRequests == before)
        app.leaveArtifact(in: room)
        #expect(app.windowPresentation(in: room)?.artifact == nil && app.latestRequests == before)
        // Closing the artifact with the same path used by its Close button also keeps the chat place.
        app.open(.artifact(note), room: room)
        app.closeArtifact(in: room)
        #expect(app.windowPresentation(in: room)?.artifact == nil && app.latestRequests == before)
    }

    private func savePageState(_ state: OCArtifactPageState, json: String) async -> Bool {
        await withCheckedContinuation { continuation in
            state.receive(.save(json), generation: state.generation) { result in
                if case .success(.saved) = result { continuation.resume(returning: true) }
                else { continuation.resume(returning: false) }
            }
        }
    }

    private func loadPageState(_ state: OCArtifactPageState) async -> String? {
        await withCheckedContinuation { continuation in
            state.receive(.load, generation: state.generation) { result in
                if case .success(.loaded(let json)) = result { continuation.resume(returning: json) }
                else { continuation.resume(returning: nil) }
            }
        }
    }

    private func startDictation(in thread: OCThread, recorder: StubDictationRecorder) async {
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: { false })
        thread.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: thread.id), to: destination,
                               resolve: { OCModelReference(providerID: "studio-dictation", modelID: "cohere") },
                               transcribe: { _, _ in "every word" })
        workspace.dictate(into: destination, in: thread)
        await thread.dictation.control.operation?.value
        #expect(thread.dictation.control.phase == .recording)
    }

    private func finishDictation(in thread: OCThread, recorder: StubDictationRecorder) async {
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await thread.dictation.settled()
    }
}
#endif