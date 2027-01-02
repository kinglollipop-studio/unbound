#if os(iOS) || os(macOS)
import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
struct OCQuestionDictationTests {
    private let model = OCModelReference(providerID: "fixture", modelID: "fixture")

    @Test func sendingWhileRecordingWaitsForTheLastWordsAndOnlySendsOnce() async throws {
        let api = try makeAPI()
        let raw = question(id: "send-while-recording")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: api, recorder: recorder))
        defer { draft.finish() }
        draft.answers.strings[field.key] = "Call"
        start(draft, field: field, destination: try #require(draft.destination(for: field)))
        await draft.dictation.control.operation?.value
        try #require(draft.dictation.listening)

        var sent: [String] = []
        let operation: @MainActor () async throws -> Void = { sent.append(draft.answers.strings[field.key] ?? "") }
        let submission = draft.startSubmission(.answer, operation: operation, onSuccess: {})
        #expect(recorder.stops == 1)
        #expect(draft.finishingCommit == .send)
        #expect(sent.isEmpty)
        let otherCard = try #require(open(raw, api: api))
        #expect(otherCard.startSubmission(.answer, operation: operation, onSuccess: {}) == nil)
        #expect(recorder.stops == 1)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await submission?.value
        #expect(sent == ["Call spoken words"])
    }

    @Test func failedFinalWordsNeverSendThePartialAnswerAutomatically() async throws {
        let api = try makeAPI()
        let raw = question(id: "fail-while-sending")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: api, recorder: recorder))
        defer { draft.finish() }
        draft.answers.strings[field.key] = "Call"
        let destination = try #require(draft.destination(for: field))
        draft.dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: destination,
                             resolve: { model }, transcribe: { _, _ in throw OCTranscriptionError.modelUnavailable })
        draft.started(in: field)
        await draft.dictation.control.operation?.value

        let submission = draft.startSubmission(.answer, operation: { Issue.record("Sent a partial answer") }, onSuccess: {})
        #expect(recorder.stops == 1)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await submission?.value
        #expect(draft.answers.strings[field.key] == "Call")
        #expect(draft.dictation.control.canRetry)
        #expect(draft.finishingCommit == nil)
        let otherField = try #require(OCFormData(raw: raw).fields.last)
        #expect(draft.showsControl(for: field))
        #expect(!draft.showsControl(for: otherField))
        let sendAsIs = draft.startSubmission(.answer, allowingCurrentText: true, operation: {
            #expect(draft.answers.strings[field.key] == "Call")
            throw OCError("Fixture request failed")
        }, onSuccess: { Issue.record("Accepted a failed send") })
        try #require(sendAsIs != nil)
        await sendAsIs?.value
        #expect(draft.dictation.control.canRetry, "A failed Send as is must not discard the recording.")
        #expect(draft.submission.error == "Fixture request failed")
    }

    @Test func anAcknowledgedAgentAnswerStaysSealedWhenItsEditorIsReopened() async throws {
        let api = try makeAPI()
        let raw = question(id: "stale-row-after-agent-answer")
        let target = OCDecisionTarget(api: api, sessionID: "fixture-chat", item: raw)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let cardSend = OCFormSend.shared(for: target)
        weak var oldDraft: OCQuestionAnswerDraft?
        let operation: Task<Void, Never>
        do {
            let first = try #require(open(raw, api: api))
            oldDraft = first
            let pending = first.startSubmission(.answer, operation: {
                for await _ in gate.stream {}
            }, onSuccess: {})
            operation = try #require(pending)
        }
        #expect(open(raw, api: api)?.startSubmission(.answer, operation: {}, onSuccess: {}) == nil)
        gate.continuation.finish()
        await operation.value
        #expect(oldDraft == nil)
        #expect(cardSend.completed)
        // A stale inbox callback can still hold the pending row after the editor is gone.
        let reopened = open(raw, api: api)
        #expect(reopened?.startSubmission(.answer, operation: {
            Issue.record("An already-acknowledged question was sent again")
        }, onSuccess: {}) == nil)
    }

    @Test func nextWhileRecordingKeepsTheOriginalFieldAndAdvancesOnce() async throws {
        let api = try makeAPI()
        let raw = question(id: "next-while-recording")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: api, recorder: recorder))
        defer { draft.finish() }
        start(draft, field: field, destination: try #require(draft.destination(for: field)))
        await draft.dictation.control.operation?.value

        var advances: [String] = []
        let advance: @MainActor () async -> Void = { advances.append(draft.answers.strings[field.key] ?? "") }
        let pending = try #require(draft.afterDictation(.next, perform: advance))
        #expect(draft.finishingCommit == .next)
        #expect(draft.afterDictation(.next, perform: advance) == nil)
        #expect(advances.isEmpty)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await pending.value
        #expect(advances == ["spoken words"])
        #expect(draft.finishingCommit == nil)
        #expect(!draft.finished)
    }

    @Test(arguments: [false, true])
    func finalWordsStayWithTheOriginalFieldAndRequest(_ hasDraft: Bool) async throws {
        let api = try makeAPI()
        let raw = hasDraft ? question(id: "first", fields: [
            ["key": "answer", "type": "string", "custom": true, "options": [["value": "preset", "label": "Preset"]]],
            ["key": "other", "type": "string"],
        ]) : question(id: "first")
        let form = OCFormData(raw: raw)
        let field = try #require(form.fields.first)
        let otherField = try #require(form.fields.last)
        let recorder = StubDictationRecorder()
        var draft = open(raw, api: api, recorder: recorder)
        defer { open(raw, api: api)?.finish() }
        if hasDraft {
            #expect(draft?.destination(for: field) == nil)
            draft?.answers.usingCustom.insert(field.key)
            draft?.answers.strings[field.key] = "Existing"
        }
        let dictation = try #require(draft?.dictation)
        let destination = try #require(draft?.destination(for: field))
        let firstEditor = UUID(), duplicateEditor = UUID()

        start(try #require(draft), field: field, destination: destination, editor: firstEditor)
        await dictation.control.operation?.value
        #expect(dictation.listening)
        #expect(draft?.showsControl(for: otherField) == false)

        // Move away from the field and then open another request with the same key.
        draft?.leave(field.id, editor: duplicateEditor)
        #expect(recorder.stops == 0)
        draft?.leave(field.id, editor: firstEditor)
        #expect(recorder.stops == 1)
        #expect(dictation.busy)
        let sameRequest = try #require(open(raw, api: api))
        #expect(sameRequest.startSubmission(.answer, operation: { Issue.record("Sent before final words") }, onSuccess: {}) == nil)
        let other = try #require(open(question(id: "second"), api: api))
        defer { other.finish() }
        other.answers.strings[field.key] = "Other request"
        draft?.answers.strings[otherField.key] = "Other field"
        draft = nil
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await dictation.control.operation?.value

        let reopened = try #require(open(raw, api: api))
        #expect(reopened.answers.strings[field.key] == (hasDraft ? "Existing spoken words" : "spoken words"))
        #expect(reopened.answers.strings[otherField.key] == "Other field")
        #expect(other.answers.strings[field.key] == "Other request")
        #expect(!dictation.busy)
        #expect(reopened.showsControl(for: otherField))
    }

    @Test func customMultiselectDictationDoesNotAddOrSend() async throws {
        let raw = question(id: "multi", fields: [
            ["key": "answer", "type": "multiselect", "custom": true, "default": ["Preset"]],
        ])
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: makeAPI(), recorder: recorder))
        defer { draft.finish() }
        draft.answers.usingCustom.insert(field.key)
        let destination = try #require(draft.destination(for: field))

        start(draft, field: field, destination: destination)
        await draft.dictation.control.operation?.value
        #expect(draft.dictation.listening)
        #expect(draft.finishingCommit == nil)
        draft.leave(field.id)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await draft.dictation.control.operation?.value
        await draft.dictation.delivery?.value

        #expect(draft.answers.multiDraft[field.key] == "spoken words")
        #expect(draft.answers.multi[field.key] == ["Preset"])
        #expect(draft.answers.strings.isEmpty)
        #expect(destination.place == nil)
    }

    @Test(arguments: [false, true])
    func failedFinalWordsBlockCommitUntilDiscardOrRetry(_ retry: Bool) async throws {
        let api = try makeAPI()
        let raw = question(id: "failed-final", fields: [
            ["key": "answer", "type": "multiselect", "custom": true], ["key": "other", "type": "string"],
        ])
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: api, recorder: recorder))
        defer { draft.finish() }
        draft.answers.usingCustom.insert(field.key)
        draft.answers.multiDraft[field.key] = "Partial"
        let destination = try #require(draft.destination(for: field))
        draft.dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: destination,
                             resolve: { model }, transcribe: { _, _ in
            recorder.clips += 1
            if recorder.clips == 1 { throw OCTranscriptionError.modelUnavailable }
            return "final words"
        })
        draft.started(in: field)
        await draft.dictation.control.operation?.value

        draft.leave(field.id)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await draft.dictation.control.operation?.value
        let anotherCard = try #require(open(raw, api: api))
        draft.dictation.dismissIssue() // The alert is not the owner of recovery.
        #expect(draft.dictation.control.canRetry)
        #expect(!draft.dictation.busy)
        #expect(anotherCard.blocksCommit)
        #expect(!anotherCard.acceptsMicStart)
        #expect(anotherCard.blocksEdit(for: field))
        #expect(anotherCard.startSubmission(.answer, operation: { Issue.record("Sent partial answer") }, onSuccess: {}) == nil)
        #expect(draft.answers.multi[field.key] == nil)

        if retry {
            anotherCard.dictation.retry()
            await anotherCard.dictation.control.operation?.value
        } else {
            anotherCard.dictation.discardRecording()
        }
        #expect(!anotherCard.blocksCommit)
        #expect(!anotherCard.blocksEdit(for: field))
        #expect(draft.answers.multiDraft[field.key] == (retry ? "Partial final words" : "Partial"))
        #expect(draft.answers.multi[field.key] == nil)
    }

    @Test func aFormSendOutlivesItsCardAndStaysLocked() async throws {
        let api = try makeAPI()
        var raw = question(id: "plugin-form")
        raw["metadata"] = ["kind": "question"] // A plugin form, not an agent question.
        let target = OCDecisionTarget(api: api, sessionID: "fixture-chat", item: raw)
        let first = OCFormSend.shared(for: target)
        let second = OCFormSend.shared(for: target)
        #expect(first === second)
        let hold = AsyncStream<Void>.makeStream()
        var finished = 0
        let task = first.start(.answer, operation: { for await _ in hold.stream {} }, onSuccess: { finished += 1 })
        #expect(task != nil && first.submission.isBusy && !first.completed)
        // Reopening the form while the first answer is on its way shares the same send lock.
        #expect(second.submission.isBusy)
        #expect(second.start(.answer, operation: {}, onSuccess: { Issue.record("Sent twice") }) == nil)
        hold.continuation.finish()
        await task?.value
        #expect(!first.submission.isBusy && finished == 1 && first.completed)
        #expect(OCFormSend.shared(for: target).completed)
    }

    @Test func aFormRefusalStaysVisibleOnReopeningWithoutRetainingTheOldCard() async throws {
        let api = try makeAPI()
        let target = OCDecisionTarget(api: api, sessionID: "fixture-chat", item: question(id: "form-refusal"))
        weak var old: OCFormSend?
        do {
            let first = OCFormSend.shared(for: target)
            old = first
            let pending = first.start(.answer, operation: {
                throw OCError("The fixture refused this answer.")
            }, onSuccess: { Issue.record("A refusal must not seal the request") })
            let attempt = try #require(pending)
            await attempt.value
        }
        #expect(old == nil)
        let reopened = OCFormSend.shared(for: target)
        #expect(!reopened.completed && reopened.submission.error == "The fixture refused this answer.")
        let pendingRetry = reopened.start(.answer, operation: {}, onSuccess: {})
        let retry = try #require(pendingRetry)
        await retry.value
        #expect(OCFormSend.shared(for: target).completed)
    }

    @Test func duplicateCardsShareTheSendLock() async throws {
        let api = try makeAPI()
        let raw = question(id: "duplicate")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let sendingCard = try #require(open(raw, api: api))
        let otherCard = try #require(open(raw, api: api))
        defer { sendingCard.finish() }
        let staleDestination = try #require(otherCard.destination(for: field))
        let submission = sendingCard.startSubmission(.answer, operation: { throw OCError("Fixture retry") }, onSuccess: {})
        let sending = try #require(submission)

        #expect(otherCard.submission.isBusy)
        #expect(!otherCard.acceptsMicStart)
        #expect(otherCard.destination(for: field) == nil)
        otherCard.dictation.start(scope: otherCard.scope(for: field, directory: "/fixture"), to: staleDestination,
                                  resolve: { throw OCError("Unexpected mic preflight") }, transcribe: { _, _ in "" })
        #expect(!otherCard.started(in: field))
        #expect(!otherCard.dictation.busy)
        #expect(otherCard.startSubmission(.cancel, operation: { Issue.record("Sent twice") }, onSuccess: {}) == nil)
        await sending.value
        #expect(!otherCard.submission.isBusy)
        #expect(otherCard.destination(for: field) != nil)
    }

    @Test(arguments: [false, true])
    func aCorrectionWhileTheMicIsHiddenSurvivesRetryExactlyOnce(_ multiple: Bool) async throws {
        let raw = question(id: "correct-retry", fields: [
            ["key": "answer", "type": multiple ? "multiselect" : "string", "custom": true],
            ["key": "other", "type": "string"],
        ])
        let form = OCFormData(raw: raw)
        let field = try #require(form.fields.first)
        let other = try #require(form.fields.last)
        let recorder = StubDictationRecorder()
        recorder.audio = OCDictationTestAudio.speech(seconds: 1)
        let draft = try #require(open(raw, api: makeAPI(), recorder: recorder))
        defer { draft.finish() }
        if multiple { draft.answers.usingCustom.insert(field.key) }
        func answerText() -> String? {
            multiple ? draft.answers.multiDraft[field.key] : draft.answers.strings[field.key]
        }
        let destination = try #require(draft.destination(for: field))
        draft.dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: destination,
                             resolve: { model }, transcribe: { audio, _ in
            if recorder.stops == 0 { return "call Dana" }
            recorder.clips += 1
            if recorder.clips == 1 {
                // An edit to another field must not advance this recording.
                #expect(audio.count == 64_044)
                throw OCTranscriptionError.modelUnavailable
            }
            #expect(audio.count == 32_044)
            return audio.count == 32_044 ? "tomorrow" : "call Dana tomorrow"
        })
        draft.started(in: field)
        let deadline = ContinuousClock.now + .seconds(4)
        while answerText() != "call Dana", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(answerText() == "call Dana")
        draft.answers.strings[other.key] = "Other answer"
        draft.leave(field.id)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 2))))
        await draft.dictation.control.operation?.value
        try #require(draft.dictation.control.canRetry)

        // No mic view calls edited(_:). The request sees the user's input directly.
        if multiple { draft.answers.multiDraft[field.key] = "call Dan" }
        else { draft.answers.strings[field.key] = "call Dan" }
        draft.dictation.retry()
        await draft.dictation.control.operation?.value
        #expect(answerText() == "call Dan tomorrow")
        #expect(draft.answers.strings[other.key] == "Other answer")
        #expect(!draft.blocksCommit)
    }

    enum ReachabilityLoss: Sendable { case scrolledAway, panelCover, windowCover }

    @Test(arguments: [ReachabilityLoss.scrolledAway, .panelCover, .windowCover])
    func losingReachabilityOnlyAtTheOriginFinishesIntoItsOriginalDraft(_ loss: ReachabilityLoss) async throws {
        let raw = question(id: "covered")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: makeAPI(), recorder: recorder))
        defer { draft.finish() }
        let editor = UUID()
        start(draft, field: field, destination: try #require(draft.destination(for: field)), editor: editor)
        await draft.dictation.control.operation?.value

        // Before the scroll view reports where the control is, its location isn't a reason to stop.
        let unknown = OCQuestionControlVisibility(presented: true, covered: false)
        draft.editorAvailabilityChanged(field.id, editor: editor, available: unknown.reachable)
        #expect(draft.dictation.listening)
        let unreachable: OCQuestionControlVisibility = switch loss {
        case .scrolledAway: .init(presented: true, covered: false, inViewport: false)
        case .panelCover: .init(presented: true, covered: true, inViewport: true)
        case .windowCover: .init(presented: true, covered: false, inViewport: true, windowCovered: true)
        }
        draft.editorAvailabilityChanged(field.id, editor: UUID(), available: unreachable.reachable)
        #expect(draft.dictation.listening)
        draft.editorAvailabilityChanged(field.id, editor: editor, available: unreachable.reachable)
        #expect(draft.dictation.control.phase == .finishing)
        #expect(draft.status == .finishing)
        #expect(recorder.stops == 1)
        let reachableAgain = OCQuestionControlVisibility(presented: true, covered: false, inViewport: true)
        draft.editorAvailabilityChanged(field.id, editor: editor, available: reachableAgain.reachable)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await draft.dictation.control.operation?.value

        #expect(draft.answers.strings[field.key] == "spoken words")
        #expect(recorder.starts == 1)
        #expect(!draft.blocksCommit)
        #expect(draft.status == nil)
    }

    @Test func aVisibleButtonCanStillBeCoveredOrOnAnInactiveSurface() {
        #expect(OCQuestionControlVisibility(presented: true, covered: false, inViewport: true).reachable)
        #expect(!OCQuestionControlVisibility(presented: true, covered: true, inViewport: true).reachable)
        #expect(!OCQuestionControlVisibility(presented: false, covered: false, inViewport: true).reachable)
        #expect(!OCQuestionControlVisibility(presented: false, covered: false).reachable)
    }

    @Test func stopWhileFinishingOrRetryingPreservesAudioForRetry() async throws {
        let raw = question(id: "stop-finishing")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: makeAPI(), recorder: recorder))
        defer { draft.finish() }
        start(draft, field: field, destination: try #require(draft.destination(for: field)))
        await draft.dictation.control.operation?.value

        draft.leave(field.id)
        draft.dictation.stopTranscribing()
        #expect(draft.status == .finishing)
        #expect(draft.dictation.control.stopAfterCapture)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        try #require(draft.dictation.control.canRetry)
        #expect(draft.status == .retry && draft.blocksCommit)

        draft.dictation.retry()
        #expect(draft.dictation.control.phase == .transcribing)
        #expect(draft.status == .transcribing)
        draft.dictation.stopTranscribing()
        try #require(draft.dictation.control.canRetry)
        #expect(draft.status == .retry)
        #expect(draft.answers.strings[field.key] == nil)

        draft.dictation.retry()
        await draft.dictation.control.operation?.value
        #expect(draft.answers.strings[field.key] == "spoken words")
        #expect(!draft.blocksCommit)
        #expect(draft.status == nil)
        #expect(recorder.starts == 1)
    }

    @Test func anotherQuestionCannotTakeTheMicrophoneWhileRecording() async throws {
        let api = try makeAPI()
        let workspace = OCWorkspace(api: api, profile: "question-\(UUID())")
        let raw = question(id: "owner")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: api, recorder: recorder))
        defer { draft.finish() }
        let another = OCDictation()
        #expect(!workspace.canDictateEditor(another))
        workspace.isOnline = true
        #expect(workspace.canDictateEditor(another))

        start(draft, field: field, destination: try #require(draft.destination(for: field)))
        workspace.dictatingEditor(draft.dictation)
        await draft.dictation.control.operation?.value
        #expect(!workspace.canDictateEditor(another))

        draft.leave(field.id)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await draft.dictation.control.operation?.value
        #expect(workspace.canDictateEditor(another))
    }

    @Test func aLiveVoiceCallReservesTheMicrophoneBeforeAudioStarts() async throws {
        let api = try makeAPI()
        let profile = "question-\(UUID())"
        let workspace = OCWorkspace(api: api, profile: profile)
        let session = try OCSession(raw: ["id": "fixture-chat", "title": "Fixture"])
        let thread = OCThread(client: workspace.client, session: session, profile: profile)
        let question = OCDictation()
        workspace.isOnline = true
        let voiceStart = workspace.startVoice(in: thread, makePeer: {
            Issue.record("This test must not open a voice peer")
            return UnusedQuestionVoicePeer()
        })
        let start = try #require(voiceStart)

        #expect(workspace.voice?.phase == .loading)
        #expect(!workspace.canDictateEditor(question))

        // End synchronously, before the asynchronous voice preflight can run.
        workspace.voice?.end()
        await start.value
        #expect(workspace.canDictateEditor(question))
    }

    @Test func cancelBeforeRecordingKeepsTheExistingAnswer() async throws {
        let raw = question(id: "cancel")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: makeAPI(), recorder: recorder))
        defer { draft.finish() }
        draft.answers.strings[field.key] = "Typed first"
        start(draft, field: field, destination: try #require(draft.destination(for: field)))

        draft.leave(field.id)
        #expect(draft.answers.strings[field.key] == "Typed first")
        #expect(!draft.dictation.busy)
        #expect(recorder.starts == 0)
    }

    @Test func aFinishedQuestionRejectsAStaleMicStart() async throws {
        let raw = question(id: "closed")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: makeAPI(), recorder: recorder))
        let staleDestination = try #require(draft.destination(for: field))
        draft.finish()

        draft.dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: staleDestination,
                             resolve: { model }, transcribe: { _, _ in "unexpected" })
        #expect(!draft.started(in: field))
        await draft.dictation.control.operation?.value
        #expect(!draft.dictation.busy)
        #expect(recorder.starts == 0)
    }

    @Test func unavailableTranscriptionKeepsTheDraftAndNeverStartsTheMic() async throws {
        let raw = question(id: "offline")
        let field = try #require(OCFormData(raw: raw).fields.first)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: makeAPI(), recorder: recorder))
        defer { draft.finish() }
        draft.answers.strings[field.key] = "Typed first"
        let destination = try #require(draft.destination(for: field))
        draft.dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: destination,
                             resolve: { throw OCTranscriptionError.modelUnavailable }, transcribe: { _, _ in
            Issue.record("An unavailable model must not receive audio")
            return ""
        })
        draft.started(in: field)
        await draft.dictation.control.operation?.value

        #expect(draft.dictation.issue == OCTranscriptionError.modelUnavailable.localizedDescription)
        #expect(draft.answers.strings[field.key] == "Typed first")
        #expect(recorder.starts == 0)
    }

    @Test func credentialsAndNonQuestionFormsNeverGetAnAnswerDestination() throws {
        let api = try makeAPI()
        var plugin = question(id: "plugin")
        plugin["metadata"] = ["kind": "question"] // No native tool identity.
        #expect(open(plugin, api: api) == nil)
        let raw = question(id: "fields", fields: [
            ["key": "password", "type": "string", "format": "password"],
            ["key": "verification", "type": "string", "format": "code"],
            ["key": "secure", "type": "secret"],
            ["key": "hidden", "type": "string", "hidden": true],
            ["key": "count", "type": "integer"],
            ["key": "preset", "type": "string", "options": [["value": "yes", "label": "Yes"]]],
        ])
        let draft = try #require(open(raw, api: api))
        defer { draft.finish() }
        for field in OCFormData(raw: raw).fields {
            #expect(draft.destination(for: field) == nil)
        }
    }

    @Test func anIncompleteDictationLeavesOtherFieldsUsableAndCanBeDiscarded() async throws {
        let api = try makeAPI()
        let raw = question(id: "incomplete")
        let form = OCFormData(raw: raw)
        let field = try #require(form.fields.first)
        let other = try #require(form.fields.last)
        let recorder = StubDictationRecorder()
        let draft = try #require(open(raw, api: api, recorder: recorder))
        defer { draft.finish() }
        let destination = try #require(draft.destination(for: field))
        draft.dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: destination,
                              resolve: { throw OCTranscriptionError.modelUnavailable },
                              transcribe: { _, _ in "never" })
        draft.started(in: field)
        await draft.dictation.control.operation?.value
        #expect(draft.dictation.issue == OCTranscriptionError.modelUnavailable.localizedDescription)
        #expect(draft.status == .incomplete)
        #expect(draft.showsControl(for: other))
        draft.dictation.discardRecording()
        #expect(draft.status == nil)
        #expect(draft.dictation.issue == nil)
    }

    private func start(_ draft: OCQuestionAnswerDraft, field: OCFormField, destination: OCDictation.Destination, editor: UUID? = nil) {
        draft.dictation.start(scope: draft.scope(for: field, directory: "/fixture"), to: destination,
                             resolve: { model }, transcribe: { _, _ in "spoken words" })
        draft.started(in: field, editor: editor)
    }

    private func open(_ raw: OCValue, api: OCAPI, recorder: StubDictationRecorder? = nil) -> OCQuestionAnswerDraft? {
        let target = OCDecisionTarget(api: api, sessionID: "fixture-chat", item: raw)
        return OCQuestionAnswerDraft.open(target: target, raw: raw,
                                         makeDictation: { OCDictation(control: recorder.map { OCDictationControl(recorder: $0) }) })
    }

    private func question(id: String, fields: [OCValue] = [
        ["key": "answer", "type": "string"],
        ["key": "other", "type": "string"],
    ]) -> OCValue {
        ["id": .string(id), "sessionID": "fixture-chat", "metadata": ["kind": "question", "tool": ["id": "fixture-tool"]],
         "fields": .array(fields)]
    }

    private func makeAPI() throws -> OCAPI {
        try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only")
    }
}

@MainActor
private final class UnusedQuestionVoicePeer: OCLiveAudioPeer {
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
