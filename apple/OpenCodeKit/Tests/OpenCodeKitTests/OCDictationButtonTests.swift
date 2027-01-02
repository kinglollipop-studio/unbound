#if os(iOS) || os(macOS)
import Foundation
import Observation
import Synchronization
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCDictationButtonTests {
    private let model = OCModelReference(providerID: "studio-dictation", modelID: "cohere-transcribe-2.0-8bit")
    private let scope = OCDictationControl.Scope(server: UUID(), directory: "/workspace", context: "draft-a")

    @Test func preflightFailureNeverStartsMicrophone() async {
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder)
        control.start(scope: scope, resolve: { throw OCTranscriptionError.modelUnavailable }, transcribe: { _, _ in
            Issue.record("Transcription ran without a verified model")
            return "unexpected"
        })
        #expect(control.phase == .checking)
        await control.operation?.value

        #expect(recorder.starts == 0)
        #expect(control.phase == .idle)
        #expect(control.outcome?.result == .failure(OCTranscriptionError.modelUnavailable.localizedDescription))
    }

    @Test func stopTranscribesForOriginalDraftAndKeepsCurrentEdits() async throws {
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder)
        let wave = OCDictationTestAudio.speech()
        control.start(scope: scope, resolve: { model }, transcribe: { audio, selected in
            #expect(audio == OCVoiceWAV.file(wave))
            #expect(selected == model)
            return "  new words\n"
        })
        await control.operation?.value
        #expect(control.phase == .recording)
        #expect(recorder.starts == 1)

        control.stop()
        #expect(control.phase == .finishing)
        #expect(control.canStop)
        #expect(recorder.stops == 1)
        recorder.completion?(.success(.init(pcm: wave)))
        #expect(control.phase == .transcribing)
        #expect(control.canStop)
        await control.operation?.value
        #expect(control.phase == .idle)

        let outcome = try #require(control.outcome)
        #expect(outcome.appending(to: "Latest edits", in: scope) == "Latest edits new words")
        #expect(outcome.appending(to: "Latest edits\n", in: scope) == "Latest edits\nnew words")
        #expect(outcome.appending(to: "", in: scope) == "new words")
        let anotherDraft = OCDictationControl.Scope(server: scope.server, directory: scope.directory, context: "draft-b")
        #expect(outcome.appending(to: "Latest edits", in: anotherDraft) == nil)
    }

    @Test func cancelIgnoresLateModelAndTranscript() async {
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder)
        control.start(scope: scope, resolve: {
            control.cancel()
            return model
        }, transcribe: { _, _ in
            Issue.record("Transcription ran after preflight was canceled")
            return "unexpected"
        })
        await control.operation?.value
        #expect(recorder.starts == 0)
        #expect(control.outcome == nil)

        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
            control.cancel()
            return "late transcript"
        })
        await control.operation?.value
        control.stop()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await control.operation?.value
        #expect(control.phase == .idle)
        #expect(control.outcome == nil)
    }

    @Test func lateCaptureFromCanceledDraftCannotTranscribeForNextDraft() async throws {
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder)
        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
            Issue.record("Transcription ran after microphone capture was canceled")
            return "unexpected"
        })
        await control.operation?.value
        let stale = try #require(recorder.completion)
        control.cancel()
        #expect(recorder.cancels == 1)

        let next = OCDictationControl.Scope(server: scope.server, directory: scope.directory, context: "draft-b")
        control.start(scope: next, resolve: { model }, transcribe: { _, _ in "next draft" })
        await control.operation?.value
        stale(.success(.init(pcm: Data([9]))))
        #expect(control.phase == .recording)
        #expect(control.outcome == nil)
        control.stop()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await control.operation?.value
        #expect(control.outcome?.scope == next)
        #expect(control.outcome?.result == .transcript("next draft"))
    }

    @Test func liveWordsAppearWhileRecordingAndTheFullRecordingReplacesThem() async throws {
        let recorder = StubDictationRecorder()
        recorder.audio = OCDictationTestAudio.speech(seconds: 1)
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(5))
        let complete = OCDictationTestAudio.speech()
        control.start(scope: scope, resolve: { model }, transcribe: { audio, selected in
            #expect(selected == model)
            if audio == OCVoiceWAV.file(complete) { return "Hello there." }
            recorder.clips += 1
            switch recorder.clips {
            case 1: throw OCTranscriptionError.connection
            case 2: throw OCTranscriptionError.noSpeech
            default: return " Hello the "
            }
        })
        await control.operation?.value
        let deadline = ContinuousClock.now + .seconds(5)
        while control.live?.text != "Hello the", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(control.phase == .recording)
        #expect(control.live == .init(scope: scope, text: "Hello the"))

        var draft = OCLiveDraft()
        let applied = draft.apply("Hello the", to: "Note:")
        let shown = try #require(applied)
        control.stop()
        await control.liveOperation?.value
        let sent = recorder.clips
        recorder.completion?(.success(.init(pcm: complete)))
        await control.operation?.value
        #expect(recorder.clips == sent)
        #expect(control.live == nil)
        #expect(control.outcome?.appending(to: shown, in: scope, live: draft) == "Note: Hello there.")
    }

    @Test func aLiveClipFinishingAfterStopIsIgnored() async throws {
        let recorder = StubDictationRecorder()
        recorder.audio = OCDictationTestAudio.speech(seconds: 1)
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(5))
        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
            control.stop()
            return "late words"
        })
        await control.operation?.value
        await control.liveOperation?.value
        #expect(control.phase == .finishing)
        #expect(control.live == nil)
    }

    @Test func sendFinishesTheRecordingAndMarksOnlyACompleteTranscript() async {
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(1))
        var failing = false
        func dictate(sending: Bool, issue: OCVoiceRecorder.Issue? = nil) async {
            control.clearOutcome()
            control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
                if failing { throw OCTranscriptionError.modelUnavailable }
                return "send this"
            })
            await control.operation?.value
            if sending {
                let draftOnly = control.send()
                #expect(!draftOnly)
                #expect(control.phase == .finishing)
            } else {
                control.stop()
            }
            recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(), issue: issue)))
            await control.operation?.value
        }

        await dictate(sending: true)
        #expect(control.outcome?.result == .transcript("send this"))
        #expect(control.outcome?.send == true)

        // An earlier Send never carries over to the next dictation.
        await dictate(sending: false)
        #expect(control.outcome?.send == false)

        // A recording that was cut short stays in the draft.
        await dictate(sending: true, issue: .limit)
        #expect(control.outcome?.result == .transcript("send this"))
        #expect(control.outcome?.send == false)

        failing = true
        await dictate(sending: true)
        #expect(control.outcome?.send == false)
        #expect(control.canRetry)
        failing = false
        control.retry()
        await control.operation?.value
        #expect(control.outcome?.result == .transcript("send this"))
        #expect(control.outcome?.send == false)
    }

    @Test func sendBeforeRecordingCancelsDictationAndLeavesTheDraftToSend() async {
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder)
        let idle = control.send()
        #expect(!idle)
        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in "unexpected" })
        let draftOnly = control.send()
        #expect(draftOnly)
        #expect(control.phase == .idle)
        #expect(control.outcome == nil)
        #expect(recorder.starts == 0)
    }

    @Test func aLongRecordingIsSentInShortClipsAndKeepsItsOrder() async throws {
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .seconds(60))
        control.start(scope: scope, resolve: { model }, transcribe: { audio, _ in
            #expect(audio.count <= 44 + 60 * 32_000)
            recorder.clips += 1
            return "Part \(recorder.clips)."
        })
        await control.operation?.value
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.longSpeech(seconds: 200), issue: .limit)))
        await control.operation?.value
        #expect(recorder.clips >= 4)
        let expected = (1...recorder.clips).map { "Part \($0)." }.joined(separator: " ")
        #expect(control.outcome?.result == .transcript(expected))
        #expect(control.outcome?.notice == OCVoiceRecorder.Issue.limit.errorDescription)
        #expect(!control.canRetry)
    }

    @Test func aFailedFinishKeepsTheRecordingAndRetriesOnlyWhatIsLeft() async throws {
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(1))
        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
            recorder.clips += 1
            if (2...4).contains(recorder.clips) { throw OCTranscriptionError.connection }
            return recorder.clips == 1 ? "First." : "Second."
        })
        await control.operation?.value
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.longSpeech(seconds: 70))))
        await control.operation?.value
        #expect(recorder.clips == 4)
        #expect(control.outcome?.result == .failure(OCTranscriptionError.connection.localizedDescription))
        #expect(control.canRetry)

        control.clearOutcome()
        control.retry()
        #expect(control.phase == .transcribing)
        await control.operation?.value
        #expect(recorder.clips == 5)
        #expect(control.outcome?.result == .transcript("First. Second."))
        #expect(!control.canRetry)
    }
}

/// A dictation belongs to its draft, not to the view that started it.
@MainActor
struct OCDictationTests {
    @MainActor private final class Draft {
        var text = "Note:"
        var saves = 0
        var sent: [String] = []
        var stores = true
        var accepts = true
        var transcribes = true
        var said = "call Dana"
        var clips: [Int] = []

        var destination: OCDictation.Destination {
            .init(text: Binding(get: { self.text }, set: { self.text = $0 }), save: {
                self.saves += 1
                return self.stores
            }, send: {
                guard self.accepts else { return false }
                self.sent.append(self.text)
                self.text = ""
                return true
            }, place: place)
        }
        var place: OCKeptRecording.Place?
    }

    private let profile = "fixture-" + UUID().uuidString

    private func startKept(liveInterval: Duration = .milliseconds(1),
                           transcribe: @escaping OCDictationControl.Transcribe = { _, _ in "call Dana" }) async -> OCDictation {
        draft.place = .init(profile: profile, sessionID: "ses_main")
        return await record(liveInterval: liveInterval, transcribe: transcribe)
    }

    /// The app was closed: another run finds what is on disk.
    private func reopen(_ closed: OCDictation) throws -> OCKeptRecording {
        closed.cancel()
        return try #require(OCKeptRecording.waiting(profile: profile).first)
    }

    @Test func aRecordingStaysOnlyUntilItsWordsAreSaved() async throws {
        let dictation = await startKept()
        let kept = try #require(recorder.kept)
        let writer = try #require(kept.writer())
        writer.append(Data([1, 2, 3, 4]))
        writer.close()
        #expect(kept.read()?.pcm == Data([1, 2, 3, 4]))
        #expect(OCKeptRecording.waiting(profile: profile).isEmpty) // This run still has it.
        await finish(dictation)
        #expect(draft.text == "Note: call Dana")
        #expect(kept.read() == nil)
    }

    @Test func aDelayedDraftSaveDoesNotAdvanceTheSamePreviewToANewerAudioBoundary() async throws {
        draft.stores = false
        let dictation = await startKept(liveInterval: .seconds(60))
        defer {
            dictation.cancel()
            OCKeptRecording.removeAll(profile: profile)
        }
        dictation.shows(true, in: UUID())
        let kept = try #require(recorder.kept)
        let writer = try #require(kept.writer())
        writer.append(OCDictationTestAudio.speech())
        writer.close()

        let earlier = OCDictationControl.LivePosition(end: 8_000, restart: 0, settled: "")
        let later = OCDictationControl.LivePosition(end: 16_000, restart: 0, settled: "")
        try #require(dictation.control.onLive?("call Dana", earlier) == true)
        let saved = try #require(dictation.checkpoint(for: draft.text))
        try #require(dictation.control.onLive?("call Dana", later) == true)
        dictation.draftWasSaved(saved)

        #expect(kept.read()?.shown == earlier.end)
        #expect(dictation.checkpoint(for: draft.text)?.shown == later.end)
    }

    @Test func aDraftThatCannotBeSavedKeepsTheRecording() async throws {
        draft.stores = false
        let dictation = await startKept()
        await finish(dictation)
        let kept = try #require(recorder.kept)
        #expect(draft.text == "Note: call Dana")
        #expect(kept.read() != nil)
        #expect(!dictation.arrivedUnseen) // Nothing says the words are saved.
        #expect(dictation.issue?.contains("couldn’t save your draft") == true)
        // Connecting again must not repeat words this run still has.
        #expect(OCKeptRecording.waiting(profile: profile).isEmpty)
        dictation.dismissIssue()
        #expect(kept.read() != nil)
        kept.remove()
    }

    @Test(arguments: [true, false]) func anUnsavedDraftKeepsTheRecordingUnlessItIsSent(accepts: Bool) async throws {
        draft.stores = false
        draft.accepts = accepts
        let dictation = await startKept()
        dictation.send()
        await finish(dictation)
        let kept = try #require(recorder.kept)
        #expect((kept.read() == nil) == accepts)
        kept.remove()
    }

    @Test func anAsyncSendAfterAFailedFinalSaveCarriesTheFinishedAudioCheckpoint() async throws {
        defer { OCKeptRecording.removeAll(profile: profile) }
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let destination = OCDictation.Destination(
            text: draft.destination.text, save: { false }, send: {
                // The Task launch is the first successful save. Pretend the app could exit
                // once this save completes, before the server replies.
                let kept = recorder.kept
                let checkpoint = dictation.checkpoint(for: draft.text)
                #expect(kept != nil && checkpoint?.recording == kept?.id && checkpoint?.finished == true)
                dictation.draftWasSaved(checkpoint)
                #expect(kept?.read() == nil)
                return true
            }, place: .init(profile: profile, sessionID: "ses_main", isNewTask: true)
        )
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in "call Dana" })
        await dictation.control.operation?.value
        let kept = try #require(recorder.kept)
        let writer = try #require(kept.writer())
        writer.append(OCDictationTestAudio.speech())
        writer.close()
        dictation.send()
        await finish(dictation)
    }

    @Test func dismissingAFailedTranscriptionLeavesTheMicrophoneReadyToRetry() async throws {
        draft.transcribes = false
        let dictation = await startKept { [draft] _, _ in
            guard draft.transcribes else { throw OCTranscriptionError.modelUnavailable }
            return "call Dana"
        }
        defer {
            dictation.cancel()
            OCKeptRecording.removeAll(profile: profile)
        }
        let kept = try #require(recorder.kept)
        let writer = try #require(kept.writer())
        writer.append(Data([1, 2]))
        writer.close()
        await finish(dictation)
        #expect(dictation.issue != nil)

        dictation.dismissIssue()
        #expect(dictation.issue == nil)
        #expect(dictation.control.canRetry)
        #expect(kept.read()?.pcm == Data([1, 2]))

        draft.transcribes = true
        dictation.start(scope: scope, to: draft.destination, resolve: {
            Issue.record("The microphone started a new recording instead of retrying")
            return model
        }, transcribe: { _, _ in "unexpected" })
        await dictation.control.operation?.value
        #expect(recorder.starts == 1)
        #expect(draft.text == "Note: call Dana")
        #expect(kept.read() == nil)
    }

    @Test func discardingAFailedTranscriptionRemovesTheRecording() async throws {
        let dictation = await startKept { _, _ in throw OCTranscriptionError.modelUnavailable }
        await finish(dictation)
        let kept = try #require(recorder.kept)
        #expect(dictation.control.canRetry && kept.read() != nil)
        dictation.discardRecording()
        #expect(!dictation.needsDraft)
        #expect(kept.read() == nil)
    }

    @Test func aClosedAppFinishesOnlyWhatIsNotInTheDraft() async throws {
        let first = await startKept()
        let writer = try #require(recorder.kept?.writer())
        writer.append(Data(repeating: 1, count: 6_400) + Data(repeating: 2, count: 6_401))
        recorder.kept?.mark(shown: 6_400)
        draft.text = "Note: call"
        let kept = try reopen(first)

        // The server can't take it yet, so it waits for the next connection.
        let offline = OCDictation(control: OCDictationControl(recorder: recorder))
        let waits = offline.recover(kept, scope: scope, to: draft.destination,
                                    resolve: { throw OCTranscriptionError.connection }, transcribe: { _, _ in "never" })
        #expect(waits)
        await offline.control.operation?.value
        #expect(offline.issue == nil && !offline.needsDraft)
        #expect(OCKeptRecording.waiting(profile: profile).map(\.id) == [kept.id])

        let next = OCDictation(control: OCDictationControl(recorder: recorder))
        let resumes = next.recover(kept, scope: scope, to: draft.destination, resolve: { model }, transcribe: { wav, _ in
            #expect(wav == OCVoiceWAV.file(Data(repeating: 2, count: 6_400)))
            return "Dana"
        })
        #expect(resumes)
        #expect(OCKeptRecording.waiting(profile: profile).isEmpty)
        await next.settled()
        #expect(draft.text == "Note: call Dana")
        #expect(next.arrivedUnseen)
        #expect(kept.read() == nil)
        #expect(draft.sent.isEmpty)
    }

    @Test(arguments: [true, false]) func reopeningBeforeAnyPauseReplacesThePreviewInsteadOfRepeatingIt(savesPreview: Bool) async throws {
        let heard = OCDictationTestAudio.speech(seconds: 1)
        let suffix = Data(repeating: 2, count: 6_400)
        recorder.audio = heard
        draft.stores = savesPreview
        var answered = false
        let first = await startKept(liveInterval: .milliseconds(250)) { _, _ in
            // A second preview of the same audio would accidentally checkpoint the first one.
            guard !answered else { throw OCTranscriptionError.modelUnavailable }
            answered = true
            return "call Dana"
        }
        let writer = try #require(recorder.kept?.writer())
        writer.append(heard)
        try await wait { draft.text == "Note: call Dana" && draft.saves > 0 }
        writer.append(suffix)
        writer.close()
        let kept = try reopen(first)
        defer { kept.remove() }
        #expect(kept.read()?.shown == (savesPreview ? heard.count : 0))
        if !savesPreview { draft.text = "Note:" } // Reopening reads the last saved draft.
        draft.stores = true

        let next = OCDictation(control: OCDictationControl(recorder: recorder))
        let resumes = next.recover(kept, scope: scope, to: draft.destination, resolve: { model }, transcribe: { wav, _ in
            #expect(wav == OCVoiceWAV.file(heard + suffix))
            return "call Dana tomorrow"
        })
        #expect(resumes)
        await next.settled()
        #expect(draft.text == "Note: call Dana tomorrow")
    }

    @Test func reopeningAtTheLastPauseReplacesTheClippedLiveWord() async throws {
        let speech = OCDictationTestAudio.speech(seconds: 4)
        let pause = Data(repeating: 0, count: 12_800)
        let settledEnd = 134_400
        let settled = speech + pause
        let nextWord = OCDictationTestAudio.speech(seconds: 1, amplitude: 6_000)
        let lastSyllable = Data(repeating: 3, count: 6_400)
        recorder.audio = settled
        var gotSettledSpeech = false
        let first = await startKept(liveInterval: .milliseconds(250)) { wav, _ in
            if wav == OCVoiceWAV.file(Data(settled.prefix(settledEnd))) {
                gotSettledSpeech = true
                return "call Dana"
            }
            return "tom"
        }
        let original = try #require(recorder.kept)
        let writer = try #require(original.writer())
        defer { first.cancel(); writer.close(); original.remove() }
        writer.append(settled)
        try await wait { gotSettledSpeech }
        writer.append(nextWord)
        recorder.audio = settled + nextWord
        try await wait { draft.text == "Note: call Dana tom" }
        writer.append(lastSyllable)
        writer.close()
        let kept = try reopen(first)

        let recovery = OCDictation(control: OCDictationControl(recorder: recorder))
        let started = recovery.recover(kept, scope: scope, to: draft.destination, resolve: { model }, transcribe: { wav, _ in
            #expect(wav == OCVoiceWAV.file(Data(settled.dropFirst(settledEnd)) + nextWord + lastSyllable))
            return "tomorrow"
        })
        try #require(started)
        await recovery.settled()
        #expect(draft.text == "Note: call Dana tomorrow")
        #expect(kept.read() == nil)
    }

    @Test func anEmptyPreviewDoesNotEraseOrCheckpointWordsAlreadyShown() async throws {
        let heard = OCDictationTestAudio.speech(seconds: 1)
        let more = heard + heard
        recorder.audio = heard
        var emptyPreviews = 0
        let dictation = await startKept(liveInterval: .milliseconds(250)) { wav, _ in
            if wav == OCVoiceWAV.file(more) {
                emptyPreviews += 1
                throw OCTranscriptionError.noSpeech
            }
            return "call Dana"
        }
        let kept = try #require(recorder.kept)
        let writer = try #require(kept.writer())
        defer { dictation.cancel(); writer.close(); kept.remove() }
        writer.append(heard)
        try await wait { draft.text == "Note: call Dana" }

        writer.append(heard)
        recorder.audio = more
        try await wait { emptyPreviews >= 3 }
        #expect(draft.text == "Note: call Dana")
        #expect(kept.read()?.shown == heard.count)
    }

    @Test func aSilentTailShowsAndSavesOnlyTheSettledSpeech() async throws {
        let speech = OCDictationTestAudio.speech(seconds: 4)
        let pause = Data(repeating: 0, count: 12_800)
        let settledEnd = 134_400 // Latest quiet frame with a quiet frame on either side.
        let firstAudio = speech + pause
        recorder.audio = firstAudio
        var gotSettledSpeech = false, silentPreviews = 0
        let dictation = await startKept(liveInterval: .milliseconds(250)) { wav, _ in
            if wav == OCVoiceWAV.file(Data(firstAudio.prefix(settledEnd))) {
                gotSettledSpeech = true
                return "call Dana"
            }
            silentPreviews += 1
            throw OCTranscriptionError.noSpeech
        }
        let kept = try #require(recorder.kept)
        let writer = try #require(kept.writer())
        defer { dictation.cancel(); writer.close(); kept.remove() }
        writer.append(firstAudio)
        try await wait { gotSettledSpeech }

        let tail = Data(repeating: 0, count: 32_000)
        writer.append(tail)
        recorder.audio = firstAudio + tail
        try await wait { silentPreviews >= 3 }
        #expect(draft.text == "Note: call Dana")
        #expect(kept.read()?.shown == settledEnd)
    }

    @Test func cancelingWithAnUnflushedPreviewSavesItsBoundary() async throws {
        let heard = OCDictationTestAudio.speech(seconds: 1)
        let first = await startKept()
        let kept = try #require(recorder.kept)
        defer { first.cancel(); kept.remove() }
        let writer = try #require(kept.writer())
        writer.append(heard)
        writer.close()
        first.shows(true, in: UUID())

        #expect(first.control.onLive?("call Dana", .init(end: heard.count, restart: 0, settled: "")) == true)
        #expect(draft.saves == 0)
        let reopened = try reopen(first)

        #expect(draft.saves == 1)
        #expect(reopened.read()?.shown == heard.count)
    }

    @Test func stoppingRecoveryDuringModelLookupKeepsTheRecording() async throws {
        let first = await startKept()
        let writer = try #require(recorder.kept?.writer())
        let pcm = Data([1, 2, 3, 4])
        writer.append(pcm)
        writer.close()
        let kept = try reopen(first)
        defer { kept.remove() }

        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        var resolving = false
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder))
        let started = dictation.recover(kept, scope: scope, to: draft.destination, resolve: {
            resolving = true
            for await _ in hold.stream {}
            #expect(Task.isCancelled)
            return model
        }, transcribe: { _, _ in
            Issue.record("Transcription ran after recovery was stopped")
            return "unexpected"
        })
        #expect(started)
        let lookup = try #require(dictation.control.operation)
        try await wait { resolving }
        #expect(dictation.control.phase == .transcribing && dictation.control.canStop)

        dictation.stopTranscribing()
        #expect(!dictation.needsDraft)
        hold.continuation.finish()
        await lookup.value
        await dictation.control.operation?.value
        #expect(draft.text == "Note:")
        #expect(OCKeptRecording.waiting(profile: profile).map(\.id) == [kept.id])
        #expect(kept.read()?.pcm == pcm)
    }

    @Test func cancelingBeforeTheMicrophoneIsOnLeavesNothing() async {
        draft.place = .init(profile: profile, sessionID: "ses_main")
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder))
        dictation.start(scope: scope, to: draft.destination, resolve: { model }, transcribe: { _, _ in "" })
        dictation.cancel()
        #expect(OCKeptRecording.waiting(profile: profile).isEmpty)
    }

    private let scope = OCDictationControl.Scope(server: UUID(), directory: "/workspace", context: "draft-a")
    private let model = OCModelReference(providerID: "studio-dictation", modelID: "cohere-transcribe-2.0-8bit")
    private let recorder = StubDictationRecorder()
    private let draft = Draft()

    private func record(liveInterval: Duration = .milliseconds(1),
                        transcribe: @escaping OCDictationControl.Transcribe = { _, _ in "call Dana" }) async -> OCDictation {
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: liveInterval))
        dictation.start(scope: scope, to: draft.destination, resolve: { model }, transcribe: transcribe)
        await dictation.control.operation?.value
        #expect(dictation.control.phase == .recording)
        return dictation
    }

    private func finish(_ dictation: OCDictation, issue: OCVoiceRecorder.Issue? = nil) async {
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(), issue: issue)))
        await dictation.control.operation?.value
        await dictation.delivery?.value
    }

    @Test func sendFinishesInItsOwnDraftAfterTheOwnerLeaves() async {
        let dictation = await record()
        var settled = 0
        dictation.onSettled = { settled += 1 }
        dictation.send()
        dictation.send()
        dictation.leave()
        #expect(dictation.sending)
        #expect(dictation.needsDraft)
        #expect(settled == 0)

        await finish(dictation)
        #expect(draft.sent == ["Note: call Dana"])
        #expect(!dictation.sending)
        #expect(!dictation.needsDraft)
        #expect(settled == 1)
    }

    @Test func leavingWithoutSendKeepsEveryWordInTheDraft() async {
        let dictation = await record()
        dictation.leave()
        #expect(recorder.stops == 1)
        #expect(recorder.cancels == 0)
        #expect(draft.saves == 1) // What is in the draft so far.
        await finish(dictation)
        #expect(draft.text == "Note: call Dana")
        #expect(draft.saves == 2)
        #expect(draft.sent.isEmpty)
        #expect(!dictation.needsDraft)
    }

    @MainActor private final class Sign: OCMicrophoneSign {
        var available = true
        var shown: [String] = []
        var hidden: [String?] = []
        var stop: (@MainActor () -> Void)?

        func show(_ heading: String, detail: String, limit: Date?, stop: @escaping @MainActor () -> Void) -> String? {
            guard available else { return nil }
            shown.append(heading + " " + detail)
            self.stop = stop
            return "test-activity"
        }

        func isActive(_ id: String) -> Bool { available && id == "test-activity" }

        func hide(_ id: String, notice: String?) { hidden.append(notice) }
    }

    private func recordWithSign(_ sign: Sign) async -> OCDictation {
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .milliseconds(1)))
        dictation.start(scope: scope, to: draft.destination, resolve: { model }, transcribe: { _, _ in "call Dana" })
        dictation.announce(on: sign, into: "Harbor")
        #expect(sign.shown.isEmpty) // The microphone isn't on yet.
        await dictation.control.operation?.value
        return dictation
    }

    @Test func leavingTheAppKeepsRecordingUntilTheSignStopsIt() async {
        let sign = Sign()
        let dictation = await recordWithSign(sign)
        #expect(sign.shown == ["Dictating Into “Harbor”"])
        dictation.shows(true, in: UUID())
        dictation.leaveApp()
        #expect(dictation.control.phase == .recording && recorder.stops == 0)
        #expect(draft.saves == 1)

        // No view saves the draft now, even though its message box still exists.
        #expect(dictation.control.onLive?("call", .init(end: 0, restart: 0, settled: "")) == true)
        #expect(draft.text == "Note: call" && draft.saves == 2)

        sign.stop?()
        #expect(recorder.stops == 1)
        #expect(sign.hidden == [nil])
        await finish(dictation)
        #expect(draft.text == "Note: call Dana")
    }

    @Test func leavingTheAppEndsADictationNobodyCouldSee() async {
        let sign = Sign()
        sign.available = false
        let dictation = await recordWithSign(sign)
        dictation.leaveApp()
        #expect(recorder.stops == 1)
        await finish(dictation)
        #expect(draft.text == "Note: call Dana")
        #expect(sign.hidden.isEmpty)
    }

    @Test(arguments: [false, true]) func anInterruptionSaysSoOnlyOutsideTheApp(_ outside: Bool) async {
        let sign = Sign()
        let dictation = await recordWithSign(sign)
        dictation.leaveApp()
        if !outside { dictation.returnToApp() }
        await finish(dictation, issue: .interrupted)
        #expect(sign.hidden == [outside ? "Dictation stopped" : nil])
        #expect(draft.text == "Note: call Dana")
        #expect(dictation.issue != nil)
    }

    @Test func aFailedFinishAfterSendKeepsTheRecordingAndDoesNotSend() async {
        draft.transcribes = false
        let dictation = await record { [draft] _, _ in
            guard draft.transcribes else { throw OCTranscriptionError.modelUnavailable }
            return "call Dana"
        }
        dictation.send()
        dictation.leave()
        await finish(dictation)
        #expect(draft.text == "Note:")
        #expect(draft.sent.isEmpty)
        #expect(dictation.issue != nil)
        #expect(dictation.needsDraft)

        draft.transcribes = true
        dictation.retry()
        await dictation.control.operation?.value
        #expect(draft.text == "Note: call Dana")
        #expect(draft.sent.isEmpty)
        #expect(dictation.issue == nil)
        #expect(!dictation.needsDraft)
    }

    @Test func aMessageThatCannotBeSentStaysAndSaysSo() async {
        let dictation = await record()
        draft.accepts = false
        dictation.send()
        await finish(dictation)
        #expect(draft.text == "Note: call Dana")
        #expect(dictation.issue != nil)
        dictation.dismissIssue()
        #expect(!dictation.needsDraft)
    }

    @Test func finishingDeliveryNotifiesObserversOfTheSpokenDraftState() async throws {
        let hold = AsyncStream<Void>.makeStream()
        let destination = OCDictation.Destination(
            text: draft.destination.text,
            save: draft.destination.save,
            send: {
                for await _ in hold.stream {}
                return false
            },
            place: nil
        )
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .milliseconds(1)))
        let spoken = OCSpokenDraft(dictation: dictation, destination: destination,
                                   session: try OCSession(raw: ["id": "ses_main", "title": "Chat A"]), visit: nil)
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in "call Dana" })
        await dictation.control.operation?.value
        dictation.send()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await dictation.control.operation?.value
        #expect(spoken.state == .finishing)
        let changed = Mutex(false)
        withObservationTracking { _ = spoken.state } onChange: { changed.withLock { $0 = true } }
        hold.continuation.finish()
        await dictation.delivery?.value
        #expect(changed.withLock { $0 })
        #expect(spoken.state == .stopped)
    }

    @Test func replacingAnOffscreenPreviewDoesNotAppendItsOldWords() async throws {
        recorder.audio = OCDictationTestAudio.speech(seconds: 1)
        let dictation = await record()
        let deadline = ContinuousClock.now + .seconds(5)
        while draft.text != "Note: call Dana", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(draft.text == "Note: call Dana")
        dictation.leave()
        draft.text = "Something else"
        recorder.completion?(.success(.init(pcm: recorder.audio)))
        await dictation.settled()
        #expect(draft.text == "Something else" && dictation.issue == nil)
    }

    @Test func correctingTheLiveWordsKeepsRecordingWhatFollows() async throws {
        recorder.audio = OCDictationTestAudio.speech(seconds: 1)
        let dictation = await record { [draft] audio, _ in
            draft.clips.append(audio.count - 44)
            return draft.said
        }
        try await wait { draft.text == "Note: call Dana" }
        draft.text = "Note: call Dan"
        dictation.edited(draft.text)
        #expect(dictation.control.phase == .recording)
        #expect(recorder.cancels == 0)

        // Only the second that came after those words is sent.
        draft.said = "tomorrow"
        draft.clips = []
        recorder.audio = OCDictationTestAudio.speech(seconds: 2)
        try await wait { draft.text == "Note: call Dan tomorrow" }
        #expect(draft.clips.allSatisfy { $0 == 32_000 })
        dictation.leave()
        recorder.completion?(.success(.init(pcm: recorder.audio)))
        await dictation.settled()
        #expect(draft.text == "Note: call Dan tomorrow")
        #expect(dictation.issue == nil)
    }

    @Test func anEditAfterTheLastWordIsNotAFailure() async throws {
        recorder.audio = OCDictationTestAudio.speech(seconds: 1)
        let dictation = await record()
        try await wait { draft.text == "Note: call Dana" }
        dictation.leave()
        draft.text = "Note: call Dan"
        dictation.edited(draft.text)
        recorder.completion?(.success(.init(pcm: recorder.audio)))
        await dictation.settled()
        #expect(draft.text == "Note: call Dan")
        #expect(dictation.issue == nil)
    }

    @Test func tappingWhileTheLastWordsArriveKeepsTheRecording() async {
        let hold = AsyncStream<Void>.makeStream()
        draft.transcribes = false
        let dictation = await record { [draft] _, _ in
            if !draft.transcribes { for await _ in hold.stream {} }
            return "call Dana"
        }
        dictation.control.stop()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        #expect(dictation.control.phase == .transcribing)
        dictation.stopTranscribing()
        #expect(dictation.issue != nil)
        #expect(dictation.control.canRetry)

        draft.transcribes = true
        hold.continuation.finish()
        dictation.retry()
        await dictation.settled()
        #expect(draft.text == "Note: call Dana")
        #expect(dictation.issue == nil)
    }

    @Test func editingTheRestoredPreviewDuringRecoveryKeepsOnlyWordsAfterIt() async throws {
        let profile = "recovery-edit-" + UUID().uuidString
        defer { OCKeptRecording.removeAll(profile: profile) }
        let place = OCKeptRecording.Place(profile: profile, sessionID: "ses_main")
        let kept = try #require(OCKeptRecording.create(for: place))
        let shown = Data(repeating: 1, count: 6_400)
        let after = Data(repeating: 2, count: 6_400)
        let writer = try #require(kept.writer())
        writer.append(shown + after)
        writer.close()
        var tail = OCLiveDraft()
        _ = tail.apply("Hello.", to: "")
        kept.mark(shown: shown.count, replay: .init(offset: 0, tail: tail))
        draft.text = "Hello."
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var introduced: [Int] = []
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder))
        let started = dictation.recover(kept, scope: scope, to: draft.destination, resolve: { model }, transcribe: { wav, _ in
            introduced.append(wav.count - 44)
            if introduced.count == 1 { for await _ in gate.stream {} }
            return wav.count - 44 == shown.count + after.count ? "Hello. World." : "World."
        })
        #expect(started)
        try await wait { introduced.count == 1 }
        draft.text = "Hi. Daniel"
        dictation.edited(draft.text)
        gate.continuation.finish()
        await dictation.settled()
        #expect(introduced == [shown.count + after.count, after.count])
        #expect(draft.text == "Hi. Daniel World.")
        #expect(kept.read() == nil)
    }

    @Test func aSavedEditDuringRecoveryDoesNotRepeatPreviewWords() async throws {
        let profile = "recovery-saved-edit-" + UUID().uuidString
        defer { OCKeptRecording.removeAll(profile: profile) }
        let place = OCKeptRecording.Place(profile: profile, sessionID: "ses_main")
        let kept = try #require(OCKeptRecording.create(for: place))
        let shown = Data(repeating: 1, count: 6_400)
        let after = Data(repeating: 2, count: 6_400)
        let writer = try #require(kept.writer())
        writer.append(shown + after)
        writer.close()
        var tail = OCLiveDraft()
        _ = tail.apply("Hello.", to: "")
        kept.mark(shown: shown.count, replay: .init(offset: 0, tail: tail))
        // The owner edited the saved draft before the app closed, so the preview no longer matches.
        draft.text = "Hi. Daniel"
        var introduced: [Int] = []
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder))
        let started = dictation.recover(kept, scope: scope, to: draft.destination, resolve: { model }, transcribe: { wav, _ in
            introduced.append(wav.count - 44)
            return wav.count - 44 == shown.count + after.count ? "Hello. World." : "World."
        })
        #expect(started)
        await dictation.settled()
        #expect(introduced == [after.count])
        #expect(draft.text == "Hi. Daniel World.")
        #expect(kept.read() == nil)
    }

    @Test func aFailingPassageWaitsBeforeAskingAgain() async throws {
        let recorder = StubDictationRecorder()
        recorder.audio = OCDictationTestAudio.longSpeech(seconds: 60)
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
        let passageAttempts = Mutex(0)
        let settledCalls = Mutex(0)
        control.start(scope: scope, resolve: { model }, transcribe: { wav, _ in
            if wav.count > 1_000_000 {
                passageAttempts.withLock { $0 += 1 }
                throw OCTranscriptionError.connection
            }
            settledCalls.withLock { $0 += 1 }
            return "Part."
        })
        await control.operation?.value
        defer { control.cancel() }
        try await wait { passageAttempts.withLock { $0 } >= 1 || settledCalls.withLock { $0 } > 200 }
        let before = passageAttempts.withLock { $0 }
        try await Task.sleep(for: .milliseconds(450))
        let attempts = passageAttempts.withLock { $0 } - before
        #expect(attempts <= 8, "A failed passage was retried \(attempts) times in 450 ms")
    }

    @Test func sendingBeforeRecordingWithAnEmptyDraftDoesNotSayItWasNotSent() async throws {
        let recorder = StubDictationRecorder()
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder))
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        var submissions = 0
        let destination = OCDictation.Destination(
            text: Binding(get: { "" }, set: { _ in }),
            save: { true },
            send: nil,
            capture: { .init(text: "") { _ in
                submissions += 1
                return false
            } }
        )
        dictation.start(scope: scope, to: destination, resolve: {
            for await _ in hold.stream {}
            return model
        }, transcribe: { _, _ in "unexpected" })
        #expect(dictation.control.phase == .checking)
        dictation.send()
        hold.continuation.finish()
        await dictation.settled()
        #expect(submissions == 1)
        #expect(dictation.issue == nil)
    }

    @Test func aFailedSendAfterTypingKeepsTheFinalWordsInTheDraft() async throws {
        let recorder = StubDictationRecorder()
        let dictation = OCDictation(control: OCDictationControl(recorder: recorder))
        var draftText = "Note: "
        let hold = AsyncStream<Void>.makeStream()
        let destination = OCDictation.Destination(
            text: Binding(get: { draftText }, set: { draftText = $0 }),
            save: { true },
            send: nil,
            capture: { .init(text: draftText) { _ in false } }
        )
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in
            for await _ in hold.stream {}
            return "hello"
        })
        await dictation.control.operation?.value
        #expect(dictation.control.phase == .recording)
        dictation.send()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        try await wait { dictation.control.phase == .transcribing }
        draftText = "Note: typed more"
        hold.continuation.finish()
        await dictation.settled()
        #expect(dictation.issue != nil)
        #expect(draftText.contains("hello"))
        #expect(draftText.contains("typed more"))
    }

    private func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(done())
    }
}

@MainActor
final class StubDictationRecorder: OCDictationRecording {
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var cancels = 0
    var audio = Data()
    var clips = 0
    private(set) var kept: OCKeptRecording?
    private(set) var completion: (@MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void)?

    func start(keeping kept: OCKeptRecording?,
               onCompletion: @escaping @MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void) async throws {
        starts += 1
        self.kept = kept
        completion = onCompletion
    }

    func capturedAudio(from offset: Int) async -> Data { Data(audio.dropFirst(offset)) }
    func stop() { stops += 1 }
    func cancel() { cancels += 1 }
}
#endif
