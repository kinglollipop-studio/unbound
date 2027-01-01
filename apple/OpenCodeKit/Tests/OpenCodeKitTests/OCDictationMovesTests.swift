#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

/// The owner moves around the app while speaking.
@Suite(.serialized) @MainActor
struct OCDictationMovesTests {
    private let recorder = StubDictationRecorder()
    private let workspace: OCWorkspace
    private let profile = "fixture-" + UUID().uuidString
    private let main: OCSession
    private let other: OCSession
    private let task: OCTaskRecord

    init() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        workspace = OCWorkspace(api: api, profile: profile)
        main = try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture/alpha"]])
        other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/beta"]])
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_main", "title": "Follow up",
                                        "location": ["directory": "/fixture/alpha"]])
        task = OCTaskRecord(session: child, channel: main, status: .idle, decision: nil)
        workspace.taskDirectory = OCTaskDirectory(sessions: [main, other, child], active: [])
        workspace.select(main)
        try useStubMicrophone()
    }

    private func cleanUp() {
        workspace.thread?.composer.text = ""
        workspace.deactivate()
        OCLaunchSnapshot.remove(profile: profile)
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
    }

    /// Goes in before the open chat is shown, because its message box reports to the dictation it appears with.
    private func useStubMicrophone() throws {
        try #require(workspace.thread).dictation =
            OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
    }

    /// Starts speaking in the chat that is open, as its microphone button does.
    private func speak(save: @escaping @MainActor (OCThread) -> Bool = { $0.saveDraft() }) async throws -> OCThread {
        let thread = try #require(workspace.thread)
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { save(thread) }, send: { false })
        thread.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: thread.id), to: destination,
                               resolve: { OCModelReference(providerID: "studio-dictation", modelID: "cohere") },
                               transcribe: { _, _ in "every word" })
        workspace.dictate(into: destination, in: thread)
        await thread.dictation.control.operation?.value
        #expect(thread.dictation.control.phase == .recording)
        return thread
    }

    private func finish(_ thread: OCThread) async {
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await thread.dictation.settled()
    }

    @Test func anOpenTaskLeavesTheChatRecording() async throws {
        defer { cleanUp() }
        let thread = try await speak()
        workspace.openTask(task, fromBoard: true)
        workspace.closeTask()
        #expect(thread.dictation.control.phase == .recording)
        thread.dictation.leave()
        await finish(thread)
        #expect(thread.composer.text == "every word")
    }

    @Test func aClosedTaskAndAnotherChannelKeepRecordingIntoTheSameDraft() async throws {
        defer { cleanUp() }
        workspace.openTask(task, fromBoard: true)
        try useStubMicrophone()
        let thread = try await speak()
        workspace.closeTask()
        #expect(workspace.activeID == main.id)
        #expect(thread.dictation.control.phase == .recording)
        #expect(workspace.spokenDraft?.state == .listening)

        workspace.openSpokenDraft()
        #expect(workspace.thread === thread)
        workspace.closeTask()

        workspace.select(other)
        #expect(thread.dictation.control.phase == .recording)
        #expect(workspace.spokenDraft?.state == .listening)
        workspace.spokenDraft?.dictation.leave()
        #expect(recorder.stops == 1 && recorder.cancels == 0)
        await finish(thread)
        #expect(workspace.spokenDraft?.state == .saved)
        #expect(thread.composer.text == "every word")

        workspace.openSpokenDraft()
        #expect(workspace.activeID == task.id && workspace.boardThread?.id == main.id)
        #expect(workspace.thread?.composer.text == "every word")
        #expect(workspace.spokenDraft == nil)
    }

    @Test func aDeletedConversationTakesItsDictationWithIt() async throws {
        defer { cleanUp() }
        _ = try await speak()
        workspace.select(other)
        #expect(workspace.spokenDraft?.state == .listening)
        workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": .string(main.id)]])
        #expect(workspace.spokenDraft == nil && recorder.cancels > 0)
        workspace.openSpokenDraft()
        #expect(workspace.activeID == other.id)
    }

    @Test(arguments: [false, true]) func wordsForAClosedTaskCanMoveToAnotherChat(inAnotherChannel: Bool) async throws {
        defer { cleanUp() }
        workspace.openTask(task, fromBoard: true)
        try useStubMicrophone()
        let thread = try await speak()
        workspace.closeTask()
        if inAnotherChannel { workspace.select(other) }
        let chat = try #require(workspace.thread)
        chat.composer.text = "Before."
        let move = try #require(workspace.moveSpokenDraft(to: chat))
        #expect(recorder.stops == 1)
        await finish(thread)
        await move.value
        #expect(chat.composer.text == "Before. every word")
        #expect(thread.composer.text.isEmpty)
        #expect(workspace.spokenDraft == nil)
    }

    @Test func aSavedDictationMovesOutOfTheClosedChat() async throws {
        defer { cleanUp() }
        let source = try await speak()
        workspace.select(other)
        source.dictation.leave()
        await finish(source)
        #expect(workspace.spokenDraft?.state == .saved)

        let chat = try #require(workspace.thread)
        let move = try #require(workspace.moveSpokenDraft(to: chat))
        await move.value

        #expect(chat.composer.text == "every word")
        #expect(source.composer.text.isEmpty && workspace.spokenDraft == nil)
        let sourcePath = OCDraftFile.path(profile: profile, id: source.id)
        #expect(!FileManager.default.fileExists(atPath: sourcePath.path))

        workspace.select(main)
        #expect(workspace.thread !== source)
        #expect(workspace.thread?.composer.text.isEmpty == true)
    }

    @Test func movingAnEmptyDictationReleasesItsClosedChat() async throws {
        defer { cleanUp() }
        let source = try #require(workspace.thread)
        let destination = OCDictation.Destination(
            text: Binding(get: { source.composer.text }, set: { source.composer.text = $0 }),
            save: { source.saveDraft() }, send: { false })
        source.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: source.id), to: destination,
                               resolve: { OCModelReference(providerID: "studio-dictation", modelID: "cohere") },
                               transcribe: { _, _ in "every word" })
        workspace.dictate(into: destination, in: source)
        #expect(source.dictation.control.phase == .checking)
        workspace.select(other)
        let chat = try #require(workspace.thread)
        chat.composer.text = "Before."

        let move = try #require(workspace.moveSpokenDraft(to: chat))
        await move.value

        #expect(chat.composer.text == "Before.")
        #expect(source.composer.text.isEmpty)
        workspace.select(main)
        #expect(workspace.thread !== source)
    }

    @Test func aMoveUsesTheLatestEditsAfterReopeningTheDestination() async throws {
        defer { cleanUp() }
        let source = try await speak()
        workspace.select(other)
        let chat = try #require(workspace.thread)
        chat.composer.text = "Before."
        let move = try #require(workspace.moveSpokenDraft(to: chat))

        workspace.select(task.session)
        workspace.select(other)
        let reopened = try #require(workspace.thread)
        reopened.composer.text = "Edited."
        await finish(source)
        await move.value

        #expect(reopened.composer.text == "Edited. every word")
        let path = OCDraftFile.path(profile: profile, id: other.id)
        let stored = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: path))
        #expect(stored.text == reopened.composer.text)
        #expect(source.composer.text.isEmpty && workspace.spokenDraft == nil)
    }

    @Test func anUnwritableDestinationKeepsTheSourceAndTheMoveBar() async throws {
        defer { cleanUp() }
        let source = try await speak()
        workspace.select(other)
        let chat = try #require(workspace.thread)
        chat.composer.text = "Before."
        let blocked = OCDraftFile.path(profile: profile, id: chat.id)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: blocked) }

        let move = try #require(workspace.moveSpokenDraft(to: chat))
        await finish(source)
        await move.value

        #expect(chat.composer.text == "Before.")
        #expect(source.composer.text == "every word")
        let sourcePath = OCDraftFile.path(profile: profile, id: source.id)
        let stored = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: sourcePath))
        #expect(stored.text == "every word")
        workspace.forgetSavedSpokenDraft(source.dictation)
        #expect(workspace.spokenDraft?.state == .moveFailed)

        try FileManager.default.removeItem(at: blocked)
        let retry = try #require(workspace.moveSpokenDraft(to: chat))
        await retry.value
        #expect(chat.composer.text == "Before. every word")
        #expect(source.composer.text.isEmpty && workspace.spokenDraft == nil)
        #expect(!FileManager.default.fileExists(atPath: sourcePath.path))
    }

    @Test func retryingFailedSourceCleanupDoesNotAppendTheWordsAgain() async throws {
        defer { cleanUp() }
        let canClear = Mutex(true)
        let source = try await speak { thread in
            guard canClear.withLock({ $0 }) || !thread.composer.text.isEmpty else { return false }
            return thread.saveDraft()
        }
        workspace.select(other)
        let chat = try #require(workspace.thread)
        let move = try #require(workspace.moveSpokenDraft(to: chat))
        canClear.withLock { $0 = false }
        await finish(source)
        await move.value

        #expect(chat.composer.text == "every word")
        #expect(source.composer.text == "every word")
        #expect(workspace.spokenDraft?.state == .moveFailed)
        let destinationPath = OCDraftFile.path(profile: profile, id: chat.id)
        let stored = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: destinationPath))
        #expect(stored.text == "every word")

        chat.composer.text = "Edited the moved words."
        #expect(chat.saveDraft())
        canClear.withLock { $0 = true }
        let retry = try #require(workspace.moveSpokenDraft(to: chat))
        await retry.value
        #expect(chat.composer.text == "Edited the moved words.")
        #expect(source.composer.text.isEmpty && workspace.spokenDraft == nil)
        let sourcePath = OCDraftFile.path(profile: profile, id: source.id)
        #expect(!FileManager.default.fileExists(atPath: sourcePath.path))
    }

    /// Offline, so the recording waits and the chat isn't held in memory.
    @Test func aRecordingForAnotherChatWaitsForTheServer() async throws {
        defer { cleanUp() }
        workspace.sessions = [main, other]
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = try #require(OCKeptRecording.create(for: .init(profile: profile, sessionID: other.id), in: folder))
        let writer = try #require(kept.writer())
        writer.append(Data(repeating: 1, count: 6_400))
        writer.close()
        kept.letGo()
        await workspace.recoverDictations(in: folder)
        #expect(workspace.spokenDraft?.title == other.sidebarTitle)
        #expect(workspace.spokenDraft?.state == .finishing)
        await workspace.spokenDraft?.dictation.settled()
        #expect(workspace.spokenDraft?.state == nil)
        #expect(OCKeptRecording.waiting(profile: profile, in: folder).map(\.id) == [kept.id])
        #expect(workspace.activeID == main.id)
    }

    @Test func recoveringARecordingKeepsItsOriginalModelChoiceAndSavedOffset() throws {
        defer { cleanUp() }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let place = OCKeptRecording.Place(profile: profile, sessionID: main.id)
        let choice = OCDictationChoice.server(.init(providerID: "cohere-local", modelID: "cohere-transcribe-2.0"))
        let kept = try #require(OCKeptRecording.create(for: place, dictation: choice, in: folder))
        let writer = try #require(kept.writer())
        writer.append(Data(repeating: 1, count: 6_400))
        writer.close()
        kept.mark(shown: 3_200, replay: .init(offset: 1_600, tail: nil))
        kept.letGo()

        let recovered = try #require(OCKeptRecording.waiting(profile: profile, in: folder).first)
        #expect(recovered.dictation == choice)
        #expect(recovered.read()?.shown == 3_200)
        #expect(recovered.read()?.replay?.offset == 1_600)
        #expect(recovered.read()?.pcm.count == 6_400)
    }

    @Test(arguments: [true, false]) func leavingATaskDraftReleasesItsRecordingAfterAChatStartsDictating(_ deleteParent: Bool) async throws {
        defer { cleanUp() }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let place = OCKeptRecording.Place(profile: profile, sessionID: main.id, isNewTask: true)
        let kept = try #require(OCKeptRecording.create(for: place, in: folder))
        defer {
            kept.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        let writer = try #require(kept.writer())
        writer.append(Data(repeating: 1, count: 6_400))
        writer.close()

        let draft = OCTaskDraftState.open(.init(profile: profile, parentID: main.id), draftDirectory: folder)
        let dictation = draft.dictation
        let destination = draft.dictationDestination(start: { _ in throw OCError("Unexpected task submission.") })
        let scope = OCDictationControl.Scope(server: workspace.api.scopeID, directory: "/fixture/alpha", context: main.id)
        let recovered = dictation.recover(kept, scope: scope, to: destination,
                                          resolve: { .init(providerID: "studio-dictation", modelID: "cohere") },
                                          transcribe: { _, _ in throw OCError("Fixture transcription failed.") })
        try #require(recovered)
        workspace.dictating(.init(dictation: dictation, destination: destination, session: main, isNewTask: true))
        let operation = try #require(dictation.control.operation)
        await operation.value
        await dictation.control.operation?.value
        dictation.dismissIssue()
        try #require(dictation.issue == nil && dictation.control.canRetry)

        workspace.select(other)
        try useStubMicrophone()
        let chat = try await speak()
        #expect(workspace.spokenDraft?.dictation === chat.dictation)
        #expect(OCKeptRecording.waiting(profile: profile, in: folder).isEmpty)
        if deleteParent {
            workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": .string(main.id)]])
            #expect(chat.dictation.listening)
        } else {
            workspace.deactivate()
        }
        #expect(!dictation.control.canRetry)
        #expect(OCKeptRecording.waiting(profile: profile, in: folder).map(\.id) == [kept.id])
    }

    /// A second dictation that gets the microphone once the first ends is the one that leaving the app stops.
    @Test func leavingTheAppReachesADictationStartedDuringAnotherOne() async throws {
        defer { cleanUp() }
        let first = try await speak()
        workspace.select(other)
        let second = StubDictationRecorder()
        let chat = try #require(workspace.thread)
        chat.dictation = OCDictation(control: OCDictationControl(recorder: second, liveInterval: .seconds(60)))
        let destination = OCDictation.Destination(text: Binding(get: { chat.composer.text }, set: { chat.composer.text = $0 }),
                                                  save: { chat.saveDraft() }, send: { false })
        let (models, model) = AsyncStream.makeStream(of: OCModelReference.self)
        chat.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: chat.id), to: destination, resolve: {
            for await model in models { return model }
            throw CancellationError()
        }, transcribe: { _, _ in "later words" })
        workspace.dictate(into: destination, in: chat)
        #expect(workspace.spokenDraft?.dictation === first.dictation)

        first.dictation.leave()
        await finish(first)
        model.yield(OCModelReference(providerID: "studio-dictation", modelID: "cohere"))
        await chat.dictation.control.operation?.value
        #expect(chat.dictation.control.phase == .recording)
        #expect(workspace.spokenDraft?.dictation === chat.dictation)
        workspace.spokenDraft?.dictation.leaveApp()
        #expect(second.stops == 1)
        second.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await chat.dictation.settled()
        #expect(chat.composer.text == "later words")
        chat.composer.text = ""
    }

    @Test func aSecondDictationStillCheckingIsLeftWhenTheAppGoesToTheBackground() async throws {
        defer { cleanUp() }
        let first = try #require(workspace.thread)
        let holdA = AsyncStream<Void>.makeStream()
        defer { holdA.continuation.finish() }
        let destA = OCDictation.Destination(
            text: Binding(get: { first.composer.text }, set: { first.composer.text = $0 }),
            save: { first.saveDraft() }, send: { false })
        first.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: first.id), to: destA, resolve: {
            for await _ in holdA.stream {}
            return OCModelReference(providerID: "studio-dictation", modelID: "cohere")
        }, transcribe: { _, _ in "first words" })
        workspace.dictate(into: destA, in: first)
        #expect(first.dictation.control.phase == .checking)

        workspace.select(other)
        let secondRecorder = StubDictationRecorder()
        let second = try #require(workspace.thread)
        second.dictation = OCDictation(control: OCDictationControl(recorder: secondRecorder, liveInterval: .seconds(60)))
        let holdB = AsyncStream<Void>.makeStream()
        defer { holdB.continuation.finish() }
        let destB = OCDictation.Destination(
            text: Binding(get: { second.composer.text }, set: { second.composer.text = $0 }),
            save: { second.saveDraft() }, send: { false })
        second.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: second.id), to: destB, resolve: {
            for await _ in holdB.stream {}
            return OCModelReference(providerID: "studio-dictation", modelID: "cohere")
        }, transcribe: { _, _ in "second words" })
        workspace.dictate(into: destB, in: second)
        #expect(second.dictation.control.phase == .checking)
        #expect(workspace.spokenDraft?.dictation === first.dictation)

        workspace.spokenDraft?.dictation.leaveApp()
        workspace.enterBackground(requiresVoiceStopControl: false)
        #expect(!first.dictation.busy)
        #expect(!second.dictation.busy)
    }

    @Test func spokenWordsDoNotMoveIntoAnEditingChat() async throws {
        defer { cleanUp() }
        let source = try await speak()
        workspace.select(other)
        let chat = try #require(workspace.thread)
        chat.edit(try OCMessage(raw: ["id": "msg_old", "type": "user", "text": "Old."]))
        #expect(workspace.moveSpokenDraft(to: chat) == nil)
        source.dictation.leave()
        await finish(source)
    }

    @Test func aQuietTakeDoesNotBlockWritingAVisitorNote() async throws {
        defer { cleanUp() }
        let thread = try await speak()
        defer { thread.dictation.cancel() }
        thread.dictation.control.stop(quietIfShort: true)
        #expect(thread.dictation.control.isQuietTake)
        try thread.writeVisitorFeedback("A visitor note.")
        #expect(thread.composer.text == "A visitor note.")
        #expect(!thread.dictation.control.isQuietTake)
        // Dropping the quiet take does not hand the microphone to a player early.
        #expect(!workspace.canListen)
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.25))))
        #expect(workspace.canListen)
        await thread.dictation.settled()
    }

    @Test func aQuietTakeDoesNotBlockWritingAVisitorReview() async throws {
        defer { cleanUp() }
        let thread = try await speak()
        defer { thread.dictation.cancel() }
        thread.dictation.control.stop(quietIfShort: true)
        #expect(thread.dictation.control.isQuietTake)
        let comment = OCVisitorComment(id: "1", publicationID: "art_release", version: 2, release: "release",
                                       entry: "walk.html", author: "Guest", text: "More shade, please.",
                                       createdAt: "2026-12-28T12:00:00Z", anchor: nil)
        let batch = OCVisitorFeedbackBatch(artifactID: "art_walk", artifactTitle: "A walk",
                                          quotes: [.init(comment: comment)], note: "Please check.")
        try thread.writeVisitorFeedback(batch)
        #expect(thread.composer.visitorFeedback?.quotes.first?.text == "More shade, please.")
        #expect(thread.composer.text == "Please check.")
        #expect(!thread.dictation.control.isQuietTake)
        await thread.dictation.settled()
    }

    @Test func aQuietStopOnlyHoldsCanListenUntilTheMicrophoneIsBack() async throws {
        defer { cleanUp() }
        let thread = try #require(workspace.thread)
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        defer { thread.dictation.cancel() }
        let box = UUID()
        thread.dictation.shows(true, in: box)
        let response = AsyncStream<Void>.makeStream()
        defer { response.continuation.finish() }
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: { false })
        thread.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: thread.id), to: destination,
                               resolve: { OCModelReference(providerID: "studio-dictation", modelID: "cohere") },
                               transcribe: { _, _ in
                                   for await _ in response.stream {}
                                   return "Yes."
                               })
        workspace.dictate(into: destination, in: thread)
        await thread.dictation.control.operation?.value
        #expect(thread.dictation.control.phase == .recording)

        thread.dictation.control.stop(quietIfShort: true)
        #expect(thread.dictation.control.phase == .idle && thread.dictation.control.isQuietTake)
        #expect(!workspace.canListen)
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.25))))
        // The microphone is back; waiting for the short take's words must not hold playback.
        #expect(workspace.canListen)
        response.continuation.finish()
        await thread.dictation.settled()
        #expect(thread.composer.text == "Yes.")
        #expect(workspace.canListen)
    }

    /// Stops a short take in the open chat, while its quiet words are still pending.
    private func startQuietTake() async throws -> (OCThread, UUID) {
        let thread = try #require(workspace.thread)
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let box = UUID()
        thread.dictation.shows(true, in: box)
        let destination = workspace.dictationDestination(in: thread)
        thread.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: thread.id), to: destination,
                               resolve: { OCModelReference(providerID: "studio-dictation", modelID: "cohere") },
                               transcribe: { _, _ in "yes" })
        workspace.dictate(into: destination, in: thread)
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.control.stop(quietIfShort: true)
        try #require(thread.dictation.control.isQuietTake)
        return (thread, box)
    }

    @Test func aTaskOpenedBesideAChatKeepsItsQuietDictation() async throws {
        defer { cleanUp() }
        let (thread, _) = try await startQuietTake()
        defer { thread.composer.text = "" }

        workspace.openTask(task, fromBoard: true)
        #expect(thread.dictation.control.isQuietTake)
        workspace.showsOrigin = true
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.25))))
        await thread.dictation.settled()
        #expect(thread.composer.text == "yes")
    }

    @Test func aTaskOpenedWithoutItsChatDropsTheQuietDictation() async throws {
        defer { cleanUp() }
        let (thread, box) = try await startQuietTake()
        defer { thread.composer.text = "" }

        workspace.openTask(task, fromBoard: true)
        thread.dictation.shows(false, in: box)
        #expect(!thread.dictation.control.isQuietTake)
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.25))))
        await thread.dictation.settled()
        #expect(thread.composer.text.isEmpty)
    }

    @Test func switchingToAnotherChatStillDropsTheQuietDictation() async throws {
        defer { cleanUp() }
        let (thread, _) = try await startQuietTake()
        defer { thread.composer.text = "" }

        workspace.select(other)
        #expect(!thread.dictation.control.isQuietTake)
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.25))))
        await thread.dictation.settled()
        #expect(thread.composer.text.isEmpty)
    }

    @Test func anAccidentalTapBesideATaskStillEndsAtOnce() async throws {
        defer { cleanUp() }
        let (thread, _) = try await startQuietTake()
        defer { thread.composer.text = "" }

        workspace.openTask(task, fromBoard: true)
        workspace.showsOrigin = true
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.silence(seconds: 0.2))))
        #expect(!thread.dictation.control.isQuietTake)
        await thread.dictation.settled()
        #expect(thread.composer.text.isEmpty)
    }

    @Test func spokenWordsDoNotMoveIntoAChatWithVisitorFeedback() async throws {
        defer { cleanUp() }
        let source = try await speak()
        workspace.select(other)
        let chat = try #require(workspace.thread)
        chat.composer.visitorFeedback = OCVisitorFeedbackBatch(artifactID: "a", artifactTitle: "A", quotes: [])
        #expect(workspace.moveSpokenDraft(to: chat) == nil)
        source.dictation.leave()
        await finish(source)
    }

    @Test func spokenWordsDoNotMoveIntoAnArchivedChat() async throws {
        defer { cleanUp() }
        let source = try await speak()
        workspace.select(other)
        let chat = try #require(workspace.thread)
        chat.session = try OCSession(raw: ["id": "ses_other", "title": "Other",
                                           "location": ["directory": "/fixture/beta"], "time": ["archived": 1_000]])
        #expect(workspace.moveSpokenDraft(to: chat) == nil)
        source.dictation.leave()
        await finish(source)
    }

    @Test func archivingAChatStopsItsDictation() async throws {
        defer { cleanUp() }
        let thread = try await speak()
        let archived = try OCSession(raw: ["id": "ses_main", "title": "Main",
                                           "location": ["directory": "/fixture/alpha"], "time": ["archived": 1_000]])
        workspace.acceptSession(archived)
        #expect(recorder.stops == 1)
        await finish(thread)
        #expect(thread.composer.text == "every word")
    }

    @Test func aChatArchivedWhileWordsFinishDoesNotTakeThem() async throws {
        defer { cleanUp() }
        let source = try await speak()
        workspace.select(other)
        let chat = try #require(workspace.thread)
        chat.composer.text = "Before."
        let move = try #require(workspace.moveSpokenDraft(to: chat))
        chat.session = try OCSession(raw: ["id": "ses_other", "title": "Other",
                                           "location": ["directory": "/fixture/beta"], "time": ["archived": 1_000]])
        await finish(source)
        await move.value
        #expect(chat.composer.text == "Before.")
        #expect(source.composer.text == "every word")
    }

    @Test func anOlderArchivedUpdateDoesNotStopDictation() async throws {
        defer { cleanUp() }
        let open = try OCSession(raw: ["id": "ses_main", "title": "Main",
                                       "location": ["directory": "/fixture/alpha"], "time": ["updated": 5_000]])
        workspace.acceptSession(open)
        let thread = try await speak()
        let stale = try OCSession(raw: ["id": "ses_main", "title": "Main",
                                        "location": ["directory": "/fixture/alpha"],
                                        "time": ["archived": 1_000, "updated": 1_000]])
        workspace.acceptSession(stale)
        #expect(recorder.stops == 0)
        #expect(thread.dictation.control.phase == .recording)
        thread.dictation.leave()
        await finish(thread)
    }

    @Test func aLiveVoiceCallStopsADictationStillChecking() async throws {
        defer { cleanUp() }
        let first = try #require(workspace.thread)
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        let destination = OCDictation.Destination(
            text: Binding(get: { first.composer.text }, set: { first.composer.text = $0 }),
            save: { first.saveDraft() }, send: { false })
        first.dictation.start(scope: .init(server: UUID(), directory: "/fixture", context: first.id), to: destination, resolve: {
            for await _ in hold.stream {}
            return OCModelReference(providerID: "studio-dictation", modelID: "cohere")
        }, transcribe: { _, _ in "first words" })
        workspace.dictate(into: destination, in: first)
        #expect(first.dictation.control.phase == .checking)
        let voiceStart = workspace.startVoice(in: first, makePeer: { MovesVoicePeer() })
        let start = try #require(voiceStart)
        #expect(!first.dictation.busy)
        workspace.voice?.end()
        await start.value
    }

    #if os(macOS)
    @Test func theChatButtonLeavesATaskAndThenGoesToTheNewestMessage() throws {
        defer { cleanUp() }
        let app = OpenCodeApplication()
        app.workspace = workspace
        let chat = try #require(workspace.thread)
        chat.composer.text = "Half a thought"

        // An open iPhone shows a task beside the list, with the dock still there.
        app.choose(.tasks)
        app.taskPage = task.id
        workspace.openTask(task, fromBoard: true)
        #expect(workspace.activeID == task.id)
        app.choose(.chat)
        #expect(app.tab == .chat && workspace.taskVisit == nil)
        #expect(workspace.activeID == main.id && workspace.thread === chat)
        #expect(app.latestRequests == 0)

        // Also by way of another page.
        workspace.openTask(task, fromBoard: true)
        app.choose(.make)
        #expect(workspace.taskVisit != nil)
        app.choose(.chat)
        #expect(app.tab == .chat && workspace.taskVisit == nil)
        #expect(app.latestRequests == 0)

        app.choose(.chat)
        #expect(app.latestRequests == 1 && app.tab == .chat && workspace.thread === chat)
        #expect(chat.composer.text == "Half a thought")
        app.choose(.tasks)
        app.choose(.tasks)
        #expect(app.latestRequests == 1 && app.tab == .tasks)
    }

    /// The real window, with the tasks beside the chat.
    @Test(arguments: ["main chat, task page beside it", "main chat, task's chat opened", "task's chat"])
    func theBackArrowOfATaskNeverStopsTheMicrophone(_ place: String) async throws {
        defer { cleanUp() }
        let app = OpenCodeApplication()
        app.workspace = workspace
        app.tab = .tasks
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 1400, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: OCWorkbench(app: app, workspace: workspace).frame(width: 1400, height: 900))
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        try await settle()

        if place == "task's chat" {
            app.taskPage = task.id
            workspace.openTask(task, fromBoard: true)
            try useStubMicrophone()
            try await settle()
        }
        let thread = try await speak()
        try await settle()
        #expect(thread.dictation.onScreen)
        if place != "task's chat" {
            app.taskPage = task.id
            if place == "main chat, task's chat opened" { workspace.openTask(task, fromBoard: true) }
            try await settle()
        }
        // What the arrow does on a task's page.
        app.taskPage = nil
        if workspace.taskVisit != nil { workspace.closeTask() }
        try await settle()

        #expect(workspace.activeID == main.id)
        #expect(recorder.stops == 0 && recorder.cancels == 0)
        #expect(thread.dictation.control.phase == .recording)
        #expect(thread.dictation.onScreen == (thread.id == main.id))
        thread.dictation.leave()
        await finish(thread)
        #expect(thread.composer.text == "every word")
    }
    #endif
}

@MainActor
private final class MovesVoicePeer: OCLiveAudioPeer {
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
