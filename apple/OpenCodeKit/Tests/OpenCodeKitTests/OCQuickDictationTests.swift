#if os(macOS)
import AVFoundation
import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCQuickDictationTests {
    private let scope = OCDictationControl.Scope(server: UUID(), directory: "/fixture", context: "draft")
    private let model = OCModelReference(providerID: "fixture", modelID: "speech")

    @Test(arguments: [60, 260, 1_200])
    func aQuickRoomNoiseTapStopsWithoutWaiting(_ roomLevel: Int) async throws {
        let fixture = Fixture()
        let response = AsyncStream<Void>.makeStream()
        defer { response.continuation.finish(); fixture.dictation.cancel() }
        fixture.start(scope, model) { _, _ in
            for await _ in response.stream {}
            throw OCTranscriptionError.noSpeech
        }
        await fixture.control.operation?.value
        try #require(fixture.control.phase == .recording)
        let pcm = roomAudio(seconds: 0.55, roomLevel: roomLevel, tap: true, rustle: true)
        fixture.stop()
        #expect(fixture.control.phase == .idle)
        #expect(!fixture.dictation.busy && !fixture.dictation.isSlow && !fixture.dictation.sending)
        fixture.recorder.complete(pcm)
        #expect(fixture.control.phase == .idle)
        #expect(fixture.dictation.issue == nil && !fixture.control.canRetry)
        #expect(fixture.text == "Existing draft" && fixture.saves == 0)
        response.continuation.finish()
        await fixture.dictation.settled()
        #expect(fixture.text == "Existing draft" && fixture.saves == 0)
        #expect(fixture.dictation.issue == nil && !fixture.control.canRetry)
    }

    @Test(arguments: ["yes", "no", "stop"])
    func aQuietWordInRoomNoiseCanArriveAfterTheMicIsReady(_ word: String) async throws {
        let fixture = Fixture()
        let pcm = try quietWord(word)
        defer { fixture.dictation.cancel() }
        fixture.start(scope, model) { wav, _ in
            #expect(wav == OCVoiceWAV.file(pcm))
            try await Task.sleep(for: .milliseconds(100))
            return word
        }
        await fixture.control.operation?.value
        fixture.stop()
        #expect(!fixture.dictation.busy)
        fixture.recorder.complete(pcm)
        #expect(!fixture.dictation.busy)
        #expect(fixture.text == "Existing draft")
        await fixture.dictation.settled()
        #expect(fixture.text == "Existing draft " + word)
        #expect(fixture.saves == 1 && fixture.dictation.issue == nil)
    }

    private enum Failure: CaseIterable, Sendable { case empty, failed, absent, timedOut }

    @Test(arguments: Failure.allCases)
    private func noShortTakeFailureAsksTheOwnerToRetry(_ failure: Failure) async {
        let fixture = Fixture()
        let pcm = roomAudio(seconds: 0.65, roomLevel: 340, tap: true, rustle: true)
        defer { fixture.dictation.cancel() }
        fixture.start(scope, model, available: failure != .absent) { _, _ in
            switch failure {
            case .empty: return ""
            case .failed: throw OCTranscriptionError.server(503)
            case .absent: throw OCTranscriptionError.connection
            case .timedOut:
                try await Task.sleep(for: .seconds(10))
                return "Too late."
            }
        }
        await fixture.control.operation?.value
        fixture.stop()
        fixture.recorder.complete(pcm)
        #expect(!fixture.dictation.busy && !fixture.dictation.isSlow)
        await fixture.dictation.settled()
        #expect(fixture.text == "Existing draft" && fixture.saves == 0)
        #expect(fixture.dictation.issue == nil && !fixture.control.canRetry)
    }

    @Test func aQuietTakeCancelsARealPendingUploadWithoutShowingAnIssue() async throws {
        let fixture = Fixture(quietWait: .seconds(1))
        let server = TranscriptionFixture(models: [OCTranscriptionClientTests.row()], holdUpload: true)
        defer { fixture.dictation.cancel() }
        try await server.withClient { client in
            let service = client.dictation(directory: server.directory)
            fixture.start(scope, resolve: service.resolve, transcribe: service.transcribe)
            await fixture.control.operation?.value
            try #require(fixture.control.phase == .recording)
            fixture.stop()
            let started = ContinuousClock.now
            fixture.recorder.complete(roomAudio(seconds: 0.55, roomLevel: 340, tap: true))
            #expect(!fixture.dictation.busy)
            await fixture.dictation.settled()
            #expect(started.duration(to: .now) < .seconds(2))
            #expect(server.requests.withLock { $0.filter { $0.method == "POST" }.count } == 1)
            let deadline = ContinuousClock.now + .seconds(2)
            while server.cancelledUploads.withLock({ $0 }) == 0 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(server.cancelledUploads.withLock { $0 } == 1)
            #expect(fixture.dictation.issue == nil && !fixture.control.canRetry)
            #expect(fixture.text == "Existing draft" && fixture.saves == 0)
        }
    }

    @Test func theQuietWindowExpiresEvenWhenMicrophoneTeardownDoesNotReturn() async {
        let fixture = Fixture()
        fixture.start(scope, model) { _, _ in
            Issue.record("A recording that never finished must not be uploaded")
            return "late"
        }
        await fixture.control.operation?.value
        fixture.stop()
        #expect(fixture.control.isQuietTake)
        await fixture.dictation.settled()
        fixture.recorder.complete(roomAudio(seconds: 0.6, roomLevel: 260))
        #expect(!fixture.control.isQuietTake && !fixture.dictation.busy)
        #expect(fixture.dictation.issue == nil && fixture.saves == 0)
    }

    private enum Departure: CaseIterable, Sendable { case send, emptySend, switchDraft, staleView, newRecording }

    @Test(arguments: Departure.allCases)
    private func aLateWordCannotReachASentOrSwitchedDraft(_ departure: Departure) async throws {
        let fixture = Fixture()
        if departure == .emptySend { fixture.text = "" }
        let initial = fixture.text
        let pcm = try quietWord("yes")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); fixture.dictation.cancel() }
        var began = false
        fixture.start(scope, model) { _, _ in
            began = true
            for await _ in gate.stream {}
            return "yes"
        }
        await fixture.control.operation?.value
        fixture.stop()
        fixture.recorder.complete(pcm)
        for _ in 0..<100 where !began { try await Task.sleep(for: .milliseconds(2)) }
        try #require(began)
        let old = fixture.control.operation
        switch departure {
        case .send, .emptySend: fixture.send()
        case .switchDraft: fixture.dictation.shows(false, in: fixture.box)
        case .staleView: fixture.stillOwnsDraft = false
        case .newRecording:
            fixture.start(scope, model) { _, _ in "new" }
            await fixture.control.operation?.value
            try #require(fixture.control.phase == .recording)
        }
        gate.continuation.finish()
        await old?.value
        #expect(fixture.sent == (departure == .send ? [initial] : []))
        #expect(fixture.text == (departure == .send ? "" : initial))
        #expect(fixture.dictation.issue == nil && !fixture.control.canRetry)
    }

    @Test(arguments: [40, 240, 1_200])
    func longRoomNoiseWithAnEmptyAnswerIsNotKept(_ roomLevel: Int) async throws {
        let fixture = Fixture()
        fixture.start(scope, model) { _, _ in throw OCTranscriptionError.noSpeech }
        defer { fixture.dictation.cancel() }
        await fixture.control.operation?.value
        try await Task.sleep(for: .milliseconds(1_520))
        fixture.stop()
        #expect(fixture.control.phase == .finishing)
        fixture.recorder.complete(roomAudio(seconds: 3, roomLevel: roomLevel, tap: true, rustle: true))
        await fixture.dictation.settled()
        #expect(fixture.text == "Existing draft" && fixture.saves == 0)
        #expect(fixture.dictation.issue == nil && !fixture.control.canRetry)
    }

    @Test func aLongTakeWithSpeechAndNoAnswerStillOffersRetry() async throws {
        let fixture = Fixture()
        fixture.start(scope, model) { _, _ in throw OCTranscriptionError.noSpeech }
        defer { fixture.dictation.cancel() }
        await fixture.control.operation?.value
        try await Task.sleep(for: .milliseconds(1_520))
        fixture.stop()
        #expect(fixture.control.phase == .finishing)
        fixture.recorder.complete(roomAudio(seconds: 2.1, roomLevel: 35) + (try quietWord("stop", roomLevel: 35)))
        await fixture.dictation.settled()
        #expect(fixture.text == "Existing draft")
        #expect(fixture.dictation.issue != nil && fixture.control.canRetry)
    }

    @MainActor
    private final class Fixture {
        let recorder = Recorder()
        let control: OCDictationControl
        let dictation: OCDictation
        let box = UUID()
        var text = "Existing draft"
        var saves = 0
        var sent: [String] = []
        var stillOwnsDraft = true

        init(quietWait: Duration = .milliseconds(500)) {
            control = OCDictationControl(recorder: recorder, liveInterval: .milliseconds(40),
                                         quietWait: quietWait)
            dictation = OCDictation(control: control)
            dictation.shows(true, in: box)
        }

        func start(_ scope: OCDictationControl.Scope, _ model: OCModelReference, available: Bool = true,
                   transcribe: @escaping OCDictationControl.Transcribe) {
            start(scope, resolve: {
                if !available { throw OCTranscriptionError.connection }
                return model
            }, transcribe: transcribe)
        }

        func start(_ scope: OCDictationControl.Scope, resolve: @escaping OCDictationControl.Resolve,
                   transcribe: @escaping OCDictationControl.Transcribe) {
            dictation.start(scope: scope, to: .init(
                text: Binding(get: { self.text }, set: { self.text = $0 }),
                save: { self.saves += 1; return true }, send: nil,
                acceptsQuietWords: { self.stillOwnsDraft }
            ), resolve: resolve, transcribe: transcribe)
        }

        func stop() { control.stop(quietIfShort: true) }

        func send() {
            dictation.discardQuietTake()
            guard !text.isEmpty else { return }
            sent.append(text)
            text = ""
            dictation.draftWasSent()
        }
    }

    @MainActor
    private final class Recorder: OCDictationRecording {
        private var completion: (@MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void)?

        func start(keeping kept: OCKeptRecording?,
                   onCompletion: @escaping @MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void) async throws {
            completion = onCompletion
        }

        func capturedAudio(from offset: Int) async -> Data { Data() }
        func stop() {}
        func cancel() { completion = nil }
        func complete(_ pcm: Data) { completion?(.success(.init(pcm: pcm))) }
    }

    private func quietWord(_ word: String, roomLevel: Int = 120) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".aiff")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-r", "210", "-o", url.path, word]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)

        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let length = min(file.length, AVAudioFramePosition(format.sampleRate * 0.85))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?.pointee)
        let stride = format.sampleRate / 16_000
        let frames = Int(Double(buffer.frameLength) / stride)
        let input = (0..<frames).map { channel[Int(Double($0) * stride)] }
        let peak = try #require(input.map(abs).max())
        try #require(peak > 0 && frames > 800 && frames <= 14_400)
        var samples = roomAudio(seconds: 1.0, roomLevel: roomLevel).withUnsafeBytes {
            Array($0.bindMemory(to: Int16.self)).map(Int16.init(littleEndian:))
        }
        // A quiet utterance at about −43 dBFS peak, mixed into the changing room bed.
        for (i, sample) in input.enumerated() { samples[i + 1_600] += Int16(sample / peak * 240) }
        return samples.map(\.littleEndian).withUnsafeBytes { Data($0) }
    }

    /// A varying low-frequency room bed, broadband mic noise and optional short physical sounds.
    private func roomAudio(seconds: Double, roomLevel: Int, tap: Bool = false, rustle: Bool = false) -> Data {
        let rate = 16_000
        var seed: UInt64 = 471
        var room = 0.0
        var samples: [Int16] = []
        for i in 0..<Int(seconds * Double(rate)) {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let noise = Double(Int16(truncatingIfNeeded: seed >> 32)) / 32_768
            room = 0.96 * room + 0.04 * noise
            let position = Double(i) / Double(rate)
            let click = tap && i < 144 ? noise * Double(144 - i) * 14 : 0
            let envelope = max(0, 1 - abs(position - 0.3) * 10)
            let texture = rustle ? envelope * noise * Double(roomLevel) * 0.5 : 0
            let airflow = rustle ? max(0, 1 - abs(position - 0.42) * 6) * room * Double(roomLevel) * 0.6 : 0
            let bed = (room * 4 + noise * 0.22) * Double(roomLevel)
            samples.append(Int16(bed + click + texture + airflow).littleEndian)
        }
        return samples.withUnsafeBytes { Data($0) }
    }
}
#endif
