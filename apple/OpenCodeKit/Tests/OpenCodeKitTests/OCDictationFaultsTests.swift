#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCDictationTrialTests {
    private let model = OCModelReference(providerID: "fixture", modelID: "speech")

    private func workspace() throws -> OCWorkspace {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only")
        let workspace = OCWorkspace(api: api, profile: "trial-\(UUID().uuidString)")
        workspace.isOnline = true
        return workspace
    }

    @Test func leavingTheAppLeavesTheTrialDictation() async throws {
        let workspace = try workspace()
        defer { workspace.deactivate() }
        let recorder = StubDictationRecorder()
        let trial = OCDictationTrial(dictation: OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60))))
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        trial.toggle(choice: .server(model), workspace: workspace,
                     scope: .init(server: workspace.api.scopeID, directory: "/fixture", context: "try-dictation"),
                     resolve: { for await _ in hold.stream {}; return model },
                     transcribe: { _, _ in "hello" })
        #expect(trial.dictation.control.phase == .checking)
        #expect(workspace.editorHoldsMicrophone)
        trial.background()
        #expect(!trial.dictation.busy)
        #expect(!workspace.editorHoldsMicrophone)
    }

    @Test func aTrialStopsEvenWhenItsModelChoiceIsGone() async throws {
        let workspace = try workspace()
        defer { workspace.deactivate() }
        let recorder = StubDictationRecorder()
        let trial = OCDictationTrial(dictation: OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60))))
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        trial.toggle(choice: .server(model), workspace: workspace,
                     scope: .init(server: workspace.api.scopeID, directory: "/fixture", context: "try-dictation"),
                     resolve: { for await _ in hold.stream {}; return model }, transcribe: { _, _ in "hello" })
        #expect(trial.dictation.control.phase == .checking)
        trial.stop()
        #expect(!trial.dictation.busy)
        #expect(!workspace.editorHoldsMicrophone)
    }

    @Test func stopStaysAvailableWhileTheTrialTranscribes() async throws {
        let workspace = try workspace()
        defer { workspace.deactivate() }
        let recorder = StubDictationRecorder()
        let trial = OCDictationTrial(dictation: OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60))))
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        func toggle() {
            trial.toggle(choice: .server(model), workspace: workspace,
                         scope: .init(server: workspace.api.scopeID, directory: "/fixture", context: "try-dictation"),
                         resolve: { model }, transcribe: { _, _ in for await _ in hold.stream {}; return "hello" })
        }
        toggle()
        await trial.dictation.control.operation?.value
        #expect(trial.dictation.control.phase == .recording)
        #expect(trial.canToggle(hasChoice: true, saving: false, workspace: workspace))
        #expect(trial.canToggle(hasChoice: false, saving: false, workspace: workspace))
        toggle()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        let deadline = ContinuousClock.now + .seconds(3)
        while trial.dictation.control.phase != .transcribing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(trial.dictation.control.phase == .transcribing)
        #expect(trial.canToggle(hasChoice: true, saving: false, workspace: workspace))
        toggle()
        await trial.dictation.settled()
        #expect(trial.dictation.control.canRetry)
        #expect(trial.dictation.issue != nil)
    }
}

#if os(macOS)
import AppKit

@MainActor @Suite(.serialized)
struct OCDictationHostedTests {
    private let model = OCModelReference(providerID: "fixture", modelID: "speech")

    private func workspace() throws -> OCWorkspace {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: "hosted-\(UUID().uuidString)")
        workspace.isOnline = true
        return workspace
    }

    @Test func anArchivedChatStillShowsTheDictationStopBar() async throws {
        let workspace = try workspace()
        defer { workspace.deactivate() }
        let main = try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture"]])
        workspace.taskDirectory = OCTaskDirectory(sessions: [main], active: [])
        workspace.select(main)
        let thread = try #require(workspace.thread)
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: { false })
        thread.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: thread.id), to: destination,
                               resolve: { for await _ in hold.stream {}; return model }, transcribe: { _, _ in "words" })
        workspace.dictate(into: destination, in: thread)
        thread.session = try OCSession(raw: ["id": "ses_main", "title": "Main",
                                             "location": ["directory": "/fixture"], "time": ["archived": 1_000]])
        let host = try Hosted(OCSpokenDraftBar(workspace: workspace, chat: thread, open: {}))
        defer { host.close() }
        let stop = try await host.find("dictation.elsewhere.stop")
        #expect(stop != nil)
    }

    @Test func anIncompleteQuestionOffersDiscard() async throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only")
        let raw: OCValue = ["id": "incomplete", "sessionID": "fixture-chat",
                            "metadata": ["kind": "question", "tool": ["id": "fixture-tool"]],
                            "fields": [["key": "answer", "type": "string"]]]
        let target = OCDecisionTarget(api: api, sessionID: "fixture-chat", item: raw)
        let recorder = StubDictationRecorder()
        let opened = OCQuestionAnswerDraft.open(target: target, raw: raw, makeDictation: {
            OCDictation(control: OCDictationControl(recorder: recorder))
        })
        let draft = try #require(opened)
        defer { draft.finish() }
        let field = try #require(OCFormData(raw: raw).fields.first)
        let destination = try #require(draft.destination(for: field))
        draft.dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: destination,
                              resolve: { throw OCTranscriptionError.modelUnavailable }, transcribe: { _, _ in "never" })
        draft.started(in: field)
        await draft.dictation.control.operation?.value
        #expect(draft.status == .incomplete)
        let workspace = try workspace()
        defer { workspace.deactivate() }
        let host = try Hosted(OCQuestionDictationStatus(status: .incomplete, draft: draft, workspace: workspace, visible: true)
            .environment(\.scenePhase, .active))
        defer { host.close() }
        let discard = try await host.find("opencode.form.dictation.discard")
        #expect(discard != nil)
    }

    @Test func artifactCommentsOfferRetryAndDiscardAfterLater() async throws {
        let workspace = try workspace()
        defer { workspace.deactivate() }
        let recorder = StubDictationRecorder()
        let draft = OCArtifactDraftDictation(recording: OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60))))
        let item = OCArtifactItem(location: .init(directory: "/Fixture/\(UUID())", title: "Fixture"),
                                  file: .init(path: "index.html", isDirectory: false))
        let comments = OCArtifactComments(item, profile: "hosted-\(UUID())", dictation: draft)
        comments.choose(.wholePage("index.html"))
        let destination = OCDictation.Destination(
            text: Binding(get: { comments.text }, set: { comments.text = $0 }),
            save: { true }, send: nil)
        draft.recording.start(scope: .init(server: UUID(), directory: "/fixture", context: "artifact"),
                              to: destination, resolve: { model },
                              transcribe: { _, _ in throw OCTranscriptionError.modelUnavailable })
        await draft.recording.control.operation?.value
        draft.recording.leave()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await draft.recording.settled()
        draft.recording.dismissIssue()
        #expect(draft.recording.control.canRetry)
        let host = try Hosted(OCCommentDock(comments: comments, workspace: workspace, directory: "/fixture", send: {}))
        defer { host.close() }
        let retry = try await host.find("artifacts.comments.dictation.retry")
        let discard = try await host.find("artifacts.comments.dictation.discard")
        #expect(retry != nil && discard != nil)
    }

    @Test func visitorReviewOffersRetryAndDiscardAfterLater() async throws {
        let workspace = try workspace()
        defer { workspace.deactivate() }
        let recorder = StubDictationRecorder()
        let draft = OCArtifactDraftDictation(recording: OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60))))
        let review = OCVisitorReview()
        let destination = review.dictationDestination(.comment("c1"), dictation: draft)
        review.retainDictation(.init(profile: workspace.profile, artifact: "artifact"))
        review.open("c1", done: false)
        review.notes["c1"] = "Please"
        draft.recording.start(scope: .init(server: UUID(), directory: "/fixture", context: "visitor"),
                              to: destination, resolve: { model },
                              transcribe: { _, _ in throw OCTranscriptionError.modelUnavailable })
        await draft.recording.control.operation?.value
        draft.recording.leave()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await draft.recording.settled()
        draft.recording.dismissIssue()
        #expect(draft.recording.control.canRetry)
        let comment = OCVisitorComment(id: "c1", publicationID: "pub", version: nil, release: nil, entry: nil,
                                       author: "Visitor", text: "Looks good", createdAt: "", anchor: nil)
        let row = OCVisitorReviewRow(id: "c1", number: 1, namespace: .publicLinks, comment: comment,
                                     verifiedEmail: nil, done: false, earlier: false, canSetState: false)
        let panel = OCVisitorReviewPanel(review: review, workspace: workspace, directory: "/fixture",
                                         dictationKey: .init(profile: workspace.profile, artifact: "artifact"),
                                         rows: [row], loading: false, available: true, canLoadMore: false,
                                         failed: false, problem: nil, sending: false, moving: nil,
                                         close: {}, retry: {}, loadMore: {}, toggleAll: {}, open: { _ in },
                                         setDone: { _ in }, send: { _, _ in })
        let host = try Hosted(panel)
        defer { host.close() }
        defer {
            OCUnsent.keep(nil as OCVisitorReview?, for: OCVisitorReview.DictationKey(profile: workspace.profile, artifact: "artifact"))
        }
        let retry = try await host.find("artifacts.visitor-comments.dictation.retry")
        let discard = try await host.find("artifacts.visitor-comments.dictation.discard")
        #expect(retry != nil && discard != nil)
    }
}

@MainActor
private final class Hosted<Content: View> {
    let window: NSWindow
    let host: NSHostingView<AnyView>
    private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

    init(_ view: Content, size: CGSize = CGSize(width: 420, height: 340)) throws {
        _ = NSApplication.shared
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        let offscreen = CGPoint(x: bounds.maxX + 1024, y: bounds.maxY + 1024)
        window = NSWindow(contentRect: CGRect(origin: offscreen, size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        host = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height)))
        host.wantsLayer = true
        window.contentView = host
        window.orderBack(nil)
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    }

    func find(_ id: String) async throws -> AnyObject? {
        let start = ContinuousClock.now
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if let found = Self.search(window, id: id) { return found }
            try await Task.sleep(for: .milliseconds(25))
        } while start.duration(to: .now) < .seconds(3)
        return Self.search(window, id: id)
    }

    private static func search(_ root: AnyObject, id: String) -> AnyObject? {
        var seen = Set<ObjectIdentifier>()
        func look(_ value: Any, depth: Int) -> AnyObject? {
            guard depth < 60 else { return nil }
            let element = value as AnyObject
            guard seen.insert(ObjectIdentifier(element)).inserted else { return nil }
            if element.accessibilityIdentifier?() == id { return element }
            for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                if let found = look(child, depth: depth + 1) { return found }
            }
            return nil
        }
        return look(root, depth: 0)
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
    }
}
#endif
#endif
