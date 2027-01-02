#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

/// 16-bit mono 16 kHz audio for dictation tests.
enum OCDictationTestAudio {
    static let sampleRate = 16_000

    /// A varying envelope and waveform, not a fixed tone or a claim about what the samples say.
    static func speech(seconds: Double = 0.4, amplitude: Int16 = 8_000) -> Data {
        samples(seconds: seconds) { index, count in
            let envelope = min(1, Double(min(index, count - index)) / 320)
            let wave = sin(Double(index) * .pi * 2 * (0.013 + 0.004 * Double(index) / Double(count)))
            return Int16(Double(amplitude) * envelope * wave)
        }
    }

    private static func samples(seconds: Double, _ sample: (Int, Int) -> Int16) -> Data {
        let frames = max(1, Int((Double(sampleRate) * seconds).rounded()))
        let samples = (0..<frames).map { sample($0, frames).littleEndian }
        return samples.withUnsafeBytes { Data($0) }
    }

    static func silence(seconds: Double) -> Data {
        Data(count: Int((Double(sampleRate) * seconds).rounded()) * 2)
    }

    static func longSpeech(seconds: Int, amplitude: Int16 = 8_000) -> Data {
        let second = speech(seconds: 1, amplitude: amplitude)
        var data = Data(capacity: second.count * seconds)
        for _ in 0..<seconds { data.append(second) }
        return data
    }
}

@MainActor
struct OCDictationStopTests {
    private let model = OCModelReference(providerID: "studio-dictation", modelID: "cohere-transcribe-2.0-8bit")
    private let scope = OCDictationControl.Scope(server: UUID(), directory: "/workspace", context: "draft-a")

    @Test func anAccidentalTapWithSilenceMakesNoRequestAndLeavesTheDraftAlone() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(20))
        var draft = "Existing words"
        var writes = 0
        var saves = 0
        var requests = 0
        let dictation = OCDictation(control: control)
        let destination = OCDictation.Destination(
            text: Binding(get: { draft }, set: { writes += 1; draft = $0 }),
            save: { saves += 1; return true },
            send: nil,
            place: .init(profile: "stop-\(UUID().uuidString)", sessionID: "ses_main"))
        defer { dictation.cancel() }
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in
            requests += 1
            return "Words that should not appear."
        })
        await control.operation?.value
        #expect(control.phase == .recording)

        control.stop()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.silence(seconds: 0.2))))
        await dictation.settled()

        #expect(requests == 0)
        #expect(control.phase == .idle)
        #expect(!control.canRetry)
        #expect(dictation.issue == nil)
        #expect(draft == "Existing words")
        #expect(writes == 0)
        #expect(saves == 0)
    }

    @Test func digitalSilenceNeverReachesAColdModel() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(20))
        recorder.audio = OCDictationTestAudio.silence(seconds: 1)
        var requests = 0
        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
            requests += 1
            // A short silent take shouldn't wait for even the first cold response.
            try await Task.sleep(for: .milliseconds(840))
            throw OCTranscriptionError.noSpeech
        })
        await control.operation?.value
        try await Task.sleep(for: .milliseconds(120))
        control.stop()
        recorder.completion?(.success(.init(pcm: recorder.audio)))
        try await wait { control.phase == .idle }
        #expect(requests == 0)
        #expect(control.outcome == nil)
    }

    @Test(arguments: [Int16(8_000), 120])
    func aShortWordReachesTheModelEvenWhenQuiet(_ amplitude: Int16) async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(20))
        var heard: Data?
        control.start(scope: scope, resolve: { model }, transcribe: { wav, _ in
            heard = wav
            return "Yes."
        })
        await control.operation?.value
        let word = OCDictationTestAudio.speech(seconds: 0.14, amplitude: amplitude)
        control.stop()
        recorder.completion?(.success(.init(pcm: word)))
        try await wait { control.phase == .idle }
        #expect(heard == OCVoiceWAV.file(word))
        #expect(control.outcome?.result == .transcript("Yes."))
    }

    @Test func aSlowColdModelStillGetsItsWords() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(100), connectionWait: .milliseconds(200))
        let word = OCDictationTestAudio.speech(seconds: 0.25)
        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
            // A cold model's first answer can take several seconds. Here 800 ms stands in for 8 s.
            try await Task.sleep(for: .milliseconds(800))
            return "Yes."
        }, probe: {})
        await control.operation?.value
        control.stop()
        recorder.completion?(.success(.init(pcm: word)))
        try await wait { control.phase == .idle }
        #expect(control.outcome?.result == .transcript("Yes."))
    }

    @Test func aConnectionErrorAfterALongTranscriptionIsRetried() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(100),
                                         connectionWait: .milliseconds(300))
        let word = OCDictationTestAudio.speech(seconds: 0.25)
        var attempts = 0
        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
            attempts += 1
            if attempts == 1 {
                try await Task.sleep(for: .milliseconds(250))
                throw OCTranscriptionError.connection
            }
            return "Yes."
        })
        defer { control.cancel() }
        await control.operation?.value
        try #require(control.phase == .recording)
        control.stop()
        recorder.completion?(.success(.init(pcm: word)))
        try await wait(within: .seconds(2)) { control.phase == .idle }
        #expect(control.outcome?.result == .transcript("Yes."))
        #expect(attempts == 2)
    }

    @Test func aReloadingServerIsWaitedFor() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
        let word = OCDictationTestAudio.speech(seconds: 0.25)
        let reloading = Mutex(true)
        control.start(scope: scope, resolve: {
            if reloading.withLock({ $0 }) { throw OCTranscriptionError.modelLoading }
            return model
        }, transcribe: { _, _ in
            if reloading.withLock({ $0 }) { throw OCTranscriptionError.modelLoading }
            return "Yes."
        })
        await control.operation?.value
        control.stop()
        recorder.completion?(.success(.init(pcm: word)))
        try await wait { control.phase == .transcribing }
        try await Task.sleep(for: .milliseconds(300))
        reloading.withLock { $0 = false }
        try await wait { control.phase == .idle }
        #expect(control.outcome?.result == .transcript("Yes."))
        #expect(control.canRetry == false)
    }

    @Test func anUnreachableServerGivesUpAfterAFewSecondsAndKeepsTheRecording() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50), connectionWait: .milliseconds(220))
        let word = OCDictationTestAudio.speech(seconds: 0.25)
        let reachable = Mutex(false)
        var requests = 0
        control.start(scope: scope, resolve: {
            requests += 1
            if reachable.withLock({ $0 }) { return model }
            try await Task.sleep(for: .seconds(2))
            throw OCTranscriptionError.connection
        }, transcribe: { _, _ in "Yes." })
        defer { control.cancel() }
        await control.operation?.value
        try #require(control.phase == .recording)
        control.stop()
        recorder.completion?(.success(.init(pcm: word)))
        try await wait(within: .seconds(1)) { control.phase == .idle }
        #expect(control.outcome?.result == .failure(OCTranscriptionError.connection.localizedDescription))
        #expect(control.canRetry)

        reachable.withLock { $0 = true }
        control.retry()
        await control.operation?.value
        #expect(requests >= 2)
        #expect(control.outcome?.result == .transcript("Yes."))
    }

    @Test func aReloadDoesNotHideAConnectionThatHasGoneAway() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(20),
                                         connectionWait: .milliseconds(220))
        let lookups = Mutex(0)
        control.start(scope: scope, resolve: {
            let attempt = lookups.withLock { $0 += 1; return $0 }
            if attempt == 1 { throw OCTranscriptionError.modelLoading }
            throw OCTranscriptionError.connection
        }, transcribe: { _, _ in "unexpected" })
        defer { control.cancel() }
        await control.operation?.value
        try #require(control.phase == .recording)
        control.stop()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        try await wait(within: .seconds(1)) { control.phase == .idle }
        #expect(control.outcome?.result == .failure(OCTranscriptionError.connection.localizedDescription))
        #expect(control.canRetry)
    }

    @Test func anEmptyLastClipAfterAcceptedWordsFinishesWithThoseWords() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .seconds(60))
        let dictation = OCDictation(control: control)
        var draft = "Existing words"
        var requests = 0
        let destination = OCDictation.Destination(text: Binding(get: { draft }, set: { draft = $0 }),
                                                   save: { true }, send: nil)
        defer { dictation.cancel() }
        // More than a minute splits into two passages. The first gives words; the second is
        // room silence followed by speech that rises above its floor, but comes back empty.
        let pcm = OCDictationTestAudio.longSpeech(seconds: 55)
            + OCDictationTestAudio.silence(seconds: 8)
            + OCDictationTestAudio.speech(seconds: 3)
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in
            requests += 1
            return requests == 1 ? "Hello." : ""
        })
        await control.operation?.value
        try #require(control.phase == .recording)
        control.stop()
        recorder.completion?(.success(.init(pcm: pcm)))
        await dictation.settled()
        #expect(requests >= 2)
        #expect(draft == "Existing words Hello.")
        #expect(dictation.issue == nil)
        #expect(!control.canRetry)
    }

    @Test func replayingSilenceAfterLiveWordsDoesNotFailTheDraft() async throws {
        let control = OCDictationControl(recorder: StopRecorder())
        let pcm = OCDictationTestAudio.silence(seconds: 2)
        // A saved preview's audio boundary can include a pause after the words it showed.
        control.recover(pcm, from: 0, shown: pcm.count / 2, scope: scope, resolve: { model },
                        transcribe: { _, _ in throw OCTranscriptionError.noSpeech })
        defer { control.cancel() }
        try await wait { control.phase == .idle }
        #expect(control.outcome?.result == .transcript(""))
        #expect(!control.canRetry)
    }

    @Test func aPreviouslyReachableServerCanGoAwayWhileTheOwnerRecords() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(100),
                                         connectionWait: .milliseconds(300))
        let fixture = TranscriptionFixture(models: [OCTranscriptionClientTests.row()], holdUpload: true)
        let dictation = OCDictation(control: control)
        var draft = "Existing words"
        var deviceRequests = 0
        let profile = "stop-on-device-\(UUID().uuidString)"
        let destination = OCDictation.Destination(text: Binding(get: { draft }, set: { draft = $0 }),
                                                   save: { true }, send: nil,
                                                   place: .init(profile: profile, sessionID: "ses_main"))
        defer { OCKeptRecording.removeAll(profile: profile) }
        try await fixture.withClient { client in
            let service = client.dictation(directory: fixture.directory)
            dictation.start(scope: scope, to: destination, resolve: service.resolve, transcribe: service.transcribe,
                            apple: .init(resolve: { model }, transcribe: { _, _ in
                                deviceRequests += 1
                                if deviceRequests == 1 { throw OCTranscriptionError.appleUnavailable }
                                return "Yes."
                            }),
                            probe: service.probe)
            defer { dictation.cancel() }
            await control.operation?.value
            try #require(control.phase == .recording)
            fixture.holdInfo.withLock { $0 = true }
            let original = try #require(recorder.kept)
            let pcm = OCDictationTestAudio.speech()
            let writer = try #require(original.writer())
            writer.append(pcm)
            writer.close()
            control.stop()
            recorder.completion?(.success(.init(pcm: pcm)))
            try await wait(within: .seconds(2)) { control.phase == .idle }
            #expect(fixture.requests.withLock { $0 }.contains { $0.url.path == "/api/info" })
            #expect(fixture.cancelledUploads.withLock { $0 } == 1)
            #expect(dictation.issue?.contains(OCTranscriptionError.connection.localizedDescription) == true)
            #expect(control.canRetry && dictation.canRetryWithApple)
            #expect(draft == "Existing words" && deviceRequests == 0)

            dictation.retryWithApple()
            await dictation.settled()
            #expect(draft == "Existing words" && deviceRequests == 1)
            #expect(control.canRetry)
            // Try again stays on-device after the choice. The disk copy uses it too.
            original.letGo()
            #expect(OCKeptRecording.waiting(profile: profile).first?.dictation == .apple)
            original.claim()
            dictation.retry()
            await dictation.settled()
            #expect(draft == "Existing words Yes." && deviceRequests == 2)
            #expect(dictation.issue == nil)
        }
    }

    @Test func anEmptyFinalAnswerKeepsTheLiveWordsAndTheRecording() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
        recorder.audio = OCDictationTestAudio.speech(seconds: 1, amplitude: 120)
        let dictation = OCDictation(control: control)
        var draft = "Existing words"
        let destination = OCDictation.Destination(text: Binding(get: { draft }, set: { draft = $0 }),
                                                   save: { true }, send: nil)
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in
            if recorder.stops != 0 { throw OCTranscriptionError.noSpeech }
            return "Yes."
        })
        defer { dictation.cancel() }
        try await wait { draft == "Existing words Yes." }
        control.stop()
        recorder.completion?(.success(.init(pcm: recorder.audio)))
        await dictation.settled()
        #expect(draft == "Existing words Yes.")
        #expect(control.canRetry)
    }

    @Test func noSpeechFromTheModelDoesNotDiscardAmbiguousAudioOrSendTheDraft() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(20))
        let dictation = OCDictation(control: control)
        var draft = "Existing words"
        var sent: [String] = []
        let noSpeech = Mutex(true)
        let destination = OCDictation.Destination(
            text: Binding(get: { draft }, set: { draft = $0 }),
            save: { true }, send: nil,
            capture: { .init(text: draft, submit: { sent.append($0); return true }) })
        defer { dictation.cancel() }
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in
            if noSpeech.withLock({ $0 }) { throw OCTranscriptionError.noSpeech }
            return "Yes."
        })
        await control.operation?.value
        dictation.send()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.14, amplitude: 120))))
        await dictation.settled()
        #expect(sent.isEmpty)
        #expect(draft == "Existing words")
        #expect(control.canRetry)
        #expect(dictation.issue?.contains(OCTranscriptionError.noSpeech.localizedDescription) == true)

        noSpeech.withLock { $0 = false }
        dictation.retry()
        await dictation.settled()
        #expect(draft == "Existing words Yes.")
        #expect(sent.isEmpty)
    }

    @Test func stopInEachPhaseEndsTheWait() async throws {
        // Checking: the model lookup is still running.
        do {
            let recorder = StopRecorder()
            let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
            let hold = AsyncStream<Void>.makeStream()
            defer { hold.continuation.finish() }
            control.start(scope: scope, resolve: {
                for await _ in hold.stream {}
                return model
            }, transcribe: { _, _ in "unexpected" })
            #expect(control.phase == .checking && control.canStop)
            control.stop()
            #expect(control.phase == .idle)
            #expect(recorder.starts == 0)
            #expect(control.outcome == nil)
            hold.continuation.finish()
            await control.operation?.value
        }

        // Preparing: the microphone is starting.
        do {
            let recorder = StopRecorder()
            recorder.holdStart = true
            let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
            control.start(scope: scope, resolve: { model }, transcribe: { _, _ in "unexpected" })
            try await wait { control.phase == .preparing }
            #expect(control.canStop)
            control.stop()
            #expect(control.phase == .idle)
            #expect(control.outcome == nil)
            #expect(recorder.cancels == 1)
            control.cancel()
            await control.operation?.value
        }

        // Recording: stopping a silent tap drops it with no request.
        do {
            let recorder = StopRecorder()
            let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
            var requests = 0
            control.start(scope: scope, resolve: { model }, transcribe: { _, _ in requests += 1; return "unexpected" })
            await control.operation?.value
            #expect(control.phase == .recording && control.canStop)
            control.stop()
            #expect(control.phase == .finishing && control.canStop)
            recorder.completion?(.success(.init(pcm: OCDictationTestAudio.silence(seconds: 0.2))))
            try await wait { control.phase == .idle }
            #expect(requests == 0)
            #expect(control.outcome == nil)
        }

        // Finishing: a second tap stops the wait before any request.
        do {
            let recorder = StopRecorder()
            let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
            var requests = 0
            control.start(scope: scope, resolve: { model }, transcribe: { _, _ in requests += 1; return "unexpected" })
            await control.operation?.value
            control.stop()
            #expect(control.canStop)
            control.stop()
            #expect(control.stopAfterCapture && !control.canStop)
            recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.25))))
            try await wait { control.phase == .idle }
            #expect(requests == 0)
            #expect(control.canRetry)
        }

        // Transcribing: stop ends the wait at once and keeps the recording.
        do {
            let recorder = StopRecorder()
            let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            control.start(scope: scope, resolve: { model }, transcribe: { _, _ in
                for await _ in gate.stream {}
                return "unexpected"
            })
            await control.operation?.value
            control.stop()
            recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.25))))
            try await wait { control.phase == .transcribing }
            #expect(control.canStop)
            control.stop()
            #expect(control.phase == .idle)
            #expect(control.canRetry)
            gate.continuation.finish()
            await control.operation?.value
        }
    }

    @Test(arguments: [false, true])
    func sendDuringTranscriptionWaitsForTheWholeMessageUnlessStopped(_ stop: Bool) async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(50))
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var sent: [String] = []
        var draft = "Existing words"
        let dictation = OCDictation(control: control)
        let destination = OCDictation.Destination(
            text: Binding(get: { draft }, set: { draft = $0 }),
            save: { true },
            send: nil,
            capture: { .init(text: draft, submit: { sent.append($0); return true }) })
        defer { dictation.cancel() }
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in
            for await _ in gate.stream {}
            return "Yes."
        })
        await control.operation?.value
        control.stop()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech(seconds: 0.25))))
        try await wait { control.phase == .transcribing }
        #expect(dictation.canSend)
        dictation.send()
        #expect(dictation.sending)
        #expect(sent.isEmpty)
        if stop {
            dictation.stopTranscribing()
            #expect(control.phase == .idle && !dictation.sending)
            #expect(control.canRetry)
            #expect(draft == "Existing words")
        }
        gate.continuation.finish()
        await dictation.settled()
        #expect(sent == (stop ? [] : ["Existing words Yes."]))
    }

    @Test func stoppingDuringMicrophoneTeardownCancelsSendAndKeepsTheAudio() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder)
        let dictation = OCDictation(control: control)
        var draft = "Existing words"
        var sent: [String] = []
        var requests = 0
        let destination = OCDictation.Destination(
            text: Binding(get: { draft }, set: { draft = $0 }), save: { true }, send: nil,
            capture: { .init(text: draft, submit: { sent.append($0); return true }) })
        defer { dictation.cancel() }
        dictation.start(scope: scope, to: destination, resolve: { model }, transcribe: { _, _ in
            requests += 1
            return "Yes."
        })
        await control.operation?.value

        dictation.send()
        #expect(control.phase == .finishing && dictation.sending)
        dictation.stopTranscribing()
        #expect(!dictation.sending && !control.canStop)
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        try #require(control.phase == .idle && control.canRetry)
        #expect(requests == 0 && sent.isEmpty && draft == "Existing words")

        dictation.retry()
        await dictation.settled()
        #expect(requests == 1 && sent.isEmpty && draft == "Existing words Yes.")
    }

    @Test func anIsolatedButtonClickIsDropped() async throws {
        let recorder = StopRecorder()
        let control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(20))
        var requests = 0
        control.start(scope: scope, resolve: { model }, transcribe: { _, _ in requests += 1; return "unexpected" })
        await control.operation?.value
        control.stop()
        recorder.completion?(.success(.init(pcm: Data([0, 0, 0, 12, 0, 0]))))
        try await wait { control.phase == .idle }
        #expect(requests == 0)
        #expect(control.outcome == nil)
        #expect(!control.canRetry)
    }

    private func wait(within limit: Duration = .seconds(3), _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done())
    }
}

@MainActor
final class StopRecorder: OCDictationRecording {
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var cancels = 0
    var audio = Data()
    var holdStart = false
    private(set) var kept: OCKeptRecording?
    private(set) var completion: (@MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void)?

    func start(keeping kept: OCKeptRecording?,
               onCompletion: @escaping @MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void) async throws {
        starts += 1
        self.kept = kept
        completion = onCompletion
        if holdStart { try await Task.sleep(for: .seconds(60)) }
    }

    func capturedAudio(from offset: Int) async -> Data { Data(audio.dropFirst(offset)) }
    func stop() { stops += 1 }
    func cancel() { cancels += 1 }
}
#endif
