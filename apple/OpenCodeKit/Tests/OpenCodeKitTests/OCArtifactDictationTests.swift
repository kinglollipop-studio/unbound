#if os(iOS) || os(macOS)
import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor
struct OCArtifactDictationTests {
    private let model = OCModelReference(providerID: "fixture", modelID: "fixture")
    private let first = OCArtifactPart(kind: .spot, quote: "", path: "photo.png", anchor: "0.2,0.3")
    private let second = OCArtifactPart.wholePage("index.html")

    @Test(arguments: ["", "Please"])
    func addingWhileRecordingWaitsForTheLastWordsAndOnlyAddsOnce(_ typed: String) async throws {
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        let comments = draft(dictation)
        comments.choose(first)
        comments.text = typed
        start(dictation, to: try #require(comments.dictationDestination))
        await dictation.recording.control.operation?.value

        #expect(comments.canCommitComment)
        comments.add()
        comments.add()
        #expect(comments.notes.isEmpty)
        #expect(recorder.stops == 1)
        try complete(recorder)
        await dictation.recording.settled()
        let expected = typed.isEmpty ? "brighten the picture" : "Please brighten the picture"
        #expect(comments.notes.map(\.text) == [expected])
        #expect(comments.notes.first?.part == first)
        #expect(comments.part == nil)
    }

    @Test func switchingPartsNeverWritesLateWordsIntoTheNewNote() async throws {
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        let comments = draft(dictation)
        comments.choose(first)
        comments.text = "Please"
        start(dictation, to: try #require(comments.dictationDestination))
        await dictation.recording.control.operation?.value

        comments.choose(second)
        #expect(comments.part == first)
        try complete(recorder)
        await dictation.recording.settled()
        #expect(comments.notes.isEmpty)
        #expect(comments.text == "Please brighten the picture")
        comments.choose(second)
        #expect(comments.part == second)
        #expect(comments.text.isEmpty)
        #expect(comments.notes.first?.text == "Please brighten the picture")
    }

    @Test(arguments: [false, true])
    func failedFinalWordsKeepTheDraftAndTheRecordingWithoutAdding(_ retry: Bool) async throws {
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        let comments = draft(dictation)
        var actionWasPendingWhenDictationSettled: Bool?
        dictation.recording.onSettled = { [weak dictation] in
            actionWasPendingWhenDictationSettled = dictation?.commit.kind != nil
        }
        comments.choose(first)
        comments.text = "Please"
        let fail = Mutex(true)
        start(dictation, to: try #require(comments.dictationDestination), transcribe: { wav, _ in
            #expect(wav == OCVoiceWAV.file(OCDictationTestAudio.speech()))
            if fail.withLock({ $0 }) { throw OCTranscriptionError.modelUnavailable }
            return "brighten the picture"
        })
        await dictation.recording.control.operation?.value

        comments.add()
        try complete(recorder)
        await dictation.recording.settled()
        #expect(comments.notes.isEmpty)
        #expect(comments.text == "Please")
        #expect(dictation.recording.control.canRetry)
        #expect(actionWasPendingWhenDictationSettled == false)
        comments.add()
        #expect(comments.notes.isEmpty)
        if retry {
            fail.withLock { $0 = false }
            dictation.recording.retry()
            await dictation.recording.settled()
            #expect(comments.notes.isEmpty && comments.text == "Please brighten the picture")
        } else {
            dictation.recording.discardRecording()
        }
        comments.add()
        #expect(comments.notes.map(\.text) == (retry ? ["Please brighten the picture"] : ["Please"]))
    }

    @Test func cancellingDuringAnAddDoesNotAddOrWriteIntoAReplacement() async throws {
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        let comments = draft(dictation)
        comments.choose(first)
        comments.text = "Please"
        start(dictation, to: try #require(comments.dictationDestination))
        await dictation.recording.control.operation?.value
        comments.add()

        comments.cancel()
        comments.choose(second)
        comments.text = "A different note"
        try complete(recorder)
        await dictation.recording.settled()
        #expect(comments.notes.isEmpty)
        #expect(comments.text == "A different note")
    }

    @Test func reattachingTheVisitorEditorDoesNotCancelItsQueuedSend() async throws {
        let review = OCVisitorReview()
        review.open("first", done: false)
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        start(dictation, to: review.dictationDestination(.comment("first"), dictation: dictation))
        await dictation.recording.control.operation?.value

        let session = OCVisitorReviewSession(review: review)
        let key = OCVisitorReview.DictationKey(profile: "visitor-" + UUID().uuidString, artifact: "art_fixture")
        defer { OCUnsent.keep(nil as OCVisitorReview?, for: key) }
        let old = UUID()
        session.attach(old)
        var sends = 0
        let pending = try #require(dictation.commit.afterDictation(.send, using: dictation.recording) { sends += 1 })
        session.detach(old, key: key)
        session.attach(UUID())
        try complete(recorder)
        await pending.value
        #expect(sends == 1)
    }

    @Test func visitorNotesKeepLateWordsWithTheOriginalComment() async throws {
        let review = OCVisitorReview()
        review.open("first", done: false)
        review.notes["first"] = "Please"
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        start(dictation, to: review.dictationDestination(.comment("first"), dictation: dictation))
        await dictation.recording.control.operation?.value

        var sends = 0
        let pending = try #require(dictation.commit.afterDictation(.send, using: dictation.recording) { sends += 1 })
        review.open("second", done: false)
        #expect(review.blocksGroupSend("first"))
        review.notes["second"] = "Different note"
        try complete(recorder)
        await pending.value
        #expect(sends == 0)
        #expect(!review.blocksGroupSend("first"))
        #expect(review.notes["first"] == "Please brighten the picture")
        #expect(review.notes["second"] == "Different note")
    }

    @Test func pressingSendAgainAfterLeavingWhileDictationFinishesSendsOnce() async throws {
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        let review = OCVisitorReview()
        review.open("first", done: false)
        review.notes["first"] = "Please"
        start(dictation, to: review.dictationDestination(.comment("first"), dictation: dictation))
        await dictation.recording.control.operation?.value

        var firstSends = 0, secondSends = 0
        let first = try #require(dictation.commit.afterDictation(.send, using: dictation.recording) { firstSends += 1 })
        dictation.leave(cancellingCommit: true)
        review.open("second", done: false)
        review.open("first", done: false)
        let second = try #require(dictation.commit.afterDictation(.send, using: dictation.recording) { secondSends += 1 })

        try complete(recorder)
        await second.value
        await dictation.recording.settled()
        #expect(firstSends == 0)
        #expect(secondSends == 1)
        #expect(review.notes["first"] == "Please brighten the picture")
        _ = first
    }

    @Test func visitorSelectionDoesNotCarryDictatedWordsIntoADifferentGroup() async throws {
        let review = OCVisitorReview()
        review.toggle("first")
        review.selectionNote = "Please"
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        start(dictation, to: review.dictationDestination(.selection(["first"]), dictation: dictation))
        await dictation.recording.control.operation?.value

        review.toggle("second")
        review.selectionNote = "A note for both"
        try complete(recorder)
        await dictation.recording.settled()
        #expect(review.selectionNote == "A note for both")
        review.toggle("second")
        #expect(review.selectionNote == "Please brighten the picture")
        review.toggle("second")
        #expect(review.selectionNote == "A note for both")
    }

    @Test func finishedVisitorWordsStayInTheDraftAfterClosingTheArtifact() async throws {
        let key = OCVisitorReview.DictationKey(profile: "test", artifact: UUID().uuidString)
        let review = OCVisitorReview()
        review.open("first", done: false)
        review.retainDictation(key)
        defer { OCUnsent.keep(nil as OCVisitorReview?, for: key) }
        let recorder = StubDictationRecorder()
        let dictation = OCArtifactDraftDictation(recording: OCDictation(control: .init(recorder: recorder)))
        start(dictation, to: review.dictationDestination(.comment("first"), dictation: dictation))
        await dictation.recording.control.operation?.value

        review.leaveNote()
        try complete(recorder)
        await dictation.recording.settled()
        review.releaseDictation(key)
        let reopened = try #require(OCUnsent.value(key, as: OCVisitorReview.self))
        #expect(reopened.notes["first"] == "brighten the picture")

        reopened.sent(["first"], isSelection: false)
        reopened.releaseDictation(key)
        #expect(OCUnsent.value(key, as: OCVisitorReview.self) == nil)
    }

    private func draft(_ dictation: OCArtifactDraftDictation) -> OCArtifactComments {
        let item = OCArtifactItem(location: .init(directory: "/Fixture/\(UUID())", title: "Fixture"),
                                  file: .init(path: "Artifacts/photo.png", isDirectory: false))
        return OCArtifactComments(item, profile: "test-artifact-dictation", dictation: dictation)
    }

    private func start(_ dictation: OCArtifactDraftDictation, to destination: OCDictation.Destination,
                       transcribe: @escaping OCDictationControl.Transcribe = { _, _ in "brighten the picture" }) {
        dictation.recording.start(scope: .init(server: UUID(), directory: "/Fixture", context: "artifact-fixture"),
                                  to: destination, resolve: { model }, transcribe: transcribe)
    }

    private func complete(_ recorder: StubDictationRecorder) throws {
        let finished = try #require(recorder.completion)
        finished(.success(.init(pcm: OCDictationTestAudio.speech())))
    }
}
#endif
