#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

/// Reader holds must not mask an explicitly requested destination in the acting window.
@Suite(.serialized) @MainActor
struct OCReaderNavigationGapTests {
    private let note = OCOpened.artifact(.init(location: OCArtifactWorkspace(directory: "/fixture/other", title: "Other"),
                                               file: .init(path: "Artifacts/Note.md", isDirectory: false)))

    @Test func openSpokenDraftReleasesADifferentHeldChatBeforeShowingItsDestination() async throws {
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:1")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let profile = "spoken-gap-" + UUID().uuidString
        let workspace = OCWorkspace(api: api, profile: profile)
        let main = try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture/main"]])
        let other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/other"]])
        workspace.sessions = [main, other]
        workspace.select(main)
        let app = OpenCodeApplication()
        app.workspace = workspace
        let scene = UUID(), otherScene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        app.updateWindowRoom(.init(), for: otherScene)
        let room = try #require(app.windowRoom(in: scene))
        let otherRoom = try #require(app.windowRoom(in: otherScene))
        let recorder = StubDictationRecorder()
        let thread = try #require(workspace.thread)
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: { false })
        thread.dictation.start(scope: .init(server: UUID(), directory: "/fixture/main", context: thread.id), to: destination,
                               resolve: { OCModelReference(providerID: "studio-dictation", modelID: "cohere") },
                               transcribe: { _, _ in "every word" })
        workspace.dictate(into: destination, in: thread)
        await thread.dictation.control.operation?.value
        #expect(thread.dictation.control.phase == .recording)
        #expect(workspace.spokenDraft?.session.id == main.id && workspace.spokenDraft?.isNewTask == false)
        defer {
            thread.dictation.cancel()
            app.sceneClosed(scene)
            app.sceneClosed(otherScene)
            workspace.deactivate()
            api.transport.retire()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
            for id in [main.id, other.id] {
                try? FileManager.default.removeItem(at: OCDraftFile.path(profile: profile, id: id))
            }
        }

        workspace.select(other)
        let otherThread = try #require(workspace.thread)
        #expect(otherThread !== thread)
        app.tab = .chat
        app.open(note, room: room, from: otherThread)
        app.open(note, room: otherRoom, from: otherThread)
        #expect(workspace.readerChat(in: scene) === otherThread)
        #expect(workspace.readerChat(in: otherScene) === otherThread)

        app.openSpokenDraft(split: false, room: room)

        #expect(workspace.activeID == main.id && workspace.thread === thread)
        #expect(workspace.readerChat(in: scene) == nil)
        #expect(app.visibleThread(in: room) === thread)
        #expect(app.tab == .chat)
        #expect(workspace.readerChat(in: otherScene) === otherThread)
    }

    @Test func openVoiceReleasesADifferentHeldChatBeforeShowingTheCall() async throws {
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:1")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let profile = "voice-gap-" + UUID().uuidString
        let workspace = OCWorkspace(api: api, profile: profile)
        let main = try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture/main"]])
        let other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/other"]])
        workspace.sessions = [main, other]
        workspace.select(main)
        let app = OpenCodeApplication()
        app.workspace = workspace
        let scene = UUID(), otherScene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        app.updateWindowRoom(.init(), for: otherScene)
        let room = try #require(app.windowRoom(in: scene))
        let otherRoom = try #require(app.windowRoom(in: otherScene))
        let mainThread = try #require(workspace.thread)
        app.tab = .chat
        app.open(note, room: room, from: mainThread)
        app.open(note, room: otherRoom, from: mainThread)
        #expect(workspace.readerChat(in: scene) === mainThread)
        #expect(workspace.readerChat(in: otherScene) === mainThread)
        defer {
            app.sceneClosed(scene)
            app.sceneClosed(otherScene)
            workspace.deactivate()
            api.transport.retire()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
            for id in [main.id, other.id] {
                try? FileManager.default.removeItem(at: OCDraftFile.path(profile: profile, id: id))
            }
        }

        workspace.select(other)
        let otherThread = try #require(workspace.thread)
        #expect(otherThread !== mainThread)
        let started = workspace.startVoice(in: otherThread, makePeer: { GapVoicePeer() })
        #expect(workspace.voice != nil)

        app.openVoice(split: false, room: room)

        #expect(workspace.activeID == other.id && workspace.thread === otherThread)
        #expect(workspace.readerChat(in: scene) == nil)
        #expect(app.visibleThread(in: room) === otherThread)
        #expect(workspace.readerChat(in: otherScene) === mainThread)
        workspace.deactivate()
        await started?.value
    }

    @Test func askingFromHelpReleasesADifferentHeldChatBeforeShowingGeneral() async throws {
        let name = "org.unbound.help-gap." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: defaults)
        let app = OpenCodeApplication(server: selection)
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:1")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let profile = "help-gap-" + UUID().uuidString
        let workspace = OCWorkspace(api: api, profile: profile)
        let general = try OCSession(raw: ["id": "ses_general", "title": "General", "location": ["directory": "/fixture/general"]])
        let other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/other"]])
        workspace.sessions = [general, other]
        workspace.select(other)
        app.workspace = workspace
        let scene = UUID(), otherScene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        app.updateWindowRoom(.init(), for: otherScene)
        let room = try #require(app.windowRoom(in: scene))
        let otherRoom = try #require(app.windowRoom(in: otherScene))
        let otherThread = try #require(workspace.thread)
        app.tab = .chat
        app.open(note, room: room, from: otherThread)
        app.open(note, room: otherRoom, from: otherThread)
        #expect(workspace.readerChat(in: scene) === otherThread)
        #expect(workspace.readerChat(in: otherScene) === otherThread)
        let visit = OCLearnVisit(defaults: defaults, alreadyPaired: true)
        defer {
            app.sceneClosed(scene)
            app.sceneClosed(otherScene)
            workspace.deactivate()
            api.transport.retire()
            defaults.removePersistentDomain(forName: name)
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
            for id in [general.id, other.id] {
                try? FileManager.default.removeItem(at: OCDraftFile.path(profile: profile, id: id))
            }
        }
        #expect(OCLearnChat.canAsk(hasWorkspace: true, visit: visit, setupRunning: app.server.isSettingUp))

        let sent = await OCLearnChat.ask("How do I share a page?", in: workspace, visit: visit, app: app, room: room)

        #expect(sent)
        #expect(workspace.activeID == general.id && workspace.thread?.id == general.id)
        #expect(workspace.thread?.id != otherThread.id)
        #expect(workspace.readerChat(in: scene) == nil)
        #expect(app.visibleThread(in: room)?.id == general.id)
        #expect(app.windowPresentation(in: room)?.artifact == nil)
        #expect(app.tab == .chat)
        #expect(workspace.readerChat(in: otherScene) === otherThread)
    }
}

@MainActor
private final class GapVoicePeer: OCLiveAudioPeer {
    var onEvent: (@MainActor @Sendable (OCLivePeerEvent) -> Void)?
    var isMuted = false
    var hasMicrophonePermission: Bool { false }
    func prepare() async throws -> String { throw CancellationError() }
    func connect(answer: String) async throws { throw CancellationError() }
    func send(_ json: String) throws { throw CancellationError() }
    func stopAudio() {}
    func close() {}
}
#endif
