#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

/// Saving settings reloads OpenCode, which then doesn't know its models for a minute or two.
@MainActor
struct OCDictationReloadTests {
    private let scope = OCDictationControl.Scope(server: UUID(), directory: "/workspace", context: "draft-a")

    /// The model is gone for 90 seconds, once this many seconds were said. The app's patience runs on
    /// real time, so the reload does too, even when a busy machine slows the speaker down.
    @Test(.serialized, arguments: [("before the first words", 0), ("while speaking", 30), ("until after Stop", 90)])
    func aReloadNeverEndsDictationOrLosesWords(_ moment: String, from: Double) async throws {
        let talker = Talker(words: 240)
        let fixture = TranscriptionFixture(models: [OCTranscriptionClientTests.row()]) { try Talker.transcript(of: $0) }
        var began: ContinuousClock.Instant?
        /// Seconds since the reload began. Nil before that.
        func reload() -> Double? {
            if began == nil, talker.seconds >= from { began = .now }
            let seconds = began.map { $0.duration(to: .now) / Talker.second }
            fixture.reloading.withLock { $0 = seconds.map { $0 < 90 } ?? false }
            return seconds
        }
        _ = reload()
        var draft = "Note:"
        try await fixture.withClient { client in
            let service = client.dictation(directory: fixture.directory)
            let dictation = OCDictation(control: OCDictationControl(recorder: talker, liveInterval: Talker.second))
            dictation.start(scope: scope, to: .init(text: Binding(get: { draft }, set: { draft = $0 }), save: { true }, send: nil),
                            resolve: service.resolve, transcribe: service.transcribe, probe: service.probe)
            await dictation.control.operation?.value
            try #require(dictation.control.phase == .recording, "Dictation ended: \(dictation.issue ?? "")")
            while !talker.finished {
                // Stop halfway through the last reload.
                if let seconds = reload(), from == 90, seconds >= 45 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let shown = draft.split(separator: " ").count - 1
            #expect(dictation.control.phase == .recording)
            // Words appear again while the owner still talks.
            if from < 90 { #expect(shown >= talker.said(secondsAgo: 12)) }

            let spoken = try talker.spoken()
            dictation.leave()
            while dictation.busy {
                _ = reload()
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(dictation.issue == nil)
            #expect(draft == "Note: " + spoken)
        }
    }

    @Test func stoppingDuringAReloadSaysTheWordsAreComingAndLetsTheOwnerLeave() async throws {
        let talker = Talker(words: 12)
        let fixture = TranscriptionFixture(models: [OCTranscriptionClientTests.row()]) { try Talker.transcript(of: $0) }
        fixture.reloading.withLock { $0 = true }
        var draft = ""
        var saved = ""
        try await fixture.withClient { client in
            let service = client.dictation(directory: fixture.directory)
            let dictation = OCDictation(control: OCDictationControl(recorder: talker, liveInterval: .milliseconds(100)))
            let destination = OCDictation.Destination(text: Binding(get: { draft }, set: { draft = $0 }),
                                                      save: { saved = draft; return true }, send: nil)
            let spoken = OCSpokenDraft(dictation: dictation, destination: destination,
                                       session: try OCSession(raw: ["id": "ses_a", "title": "Chat A"]))
            let box = UUID()
            dictation.shows(true, in: box)
            dictation.start(scope: scope, to: destination, resolve: service.resolve, transcribe: service.transcribe, probe: service.probe)
            await dictation.control.operation?.value
            while !talker.finished { try await Task.sleep(for: .milliseconds(5)) }
            dictation.control.stop()
            #expect(!dictation.isSlow)
            try await Task.sleep(for: .seconds(3))
            #expect(dictation.isSlow)
            #expect(dictation.issue == nil)

            dictation.shows(false, in: box)
            #expect(spoken.state == .finishing)
            #expect(dictation.needsDraft)
            fixture.reloading.withLock { $0 = false }
            await dictation.settled()
            #expect(!dictation.isSlow)
            #expect(spoken.state == .saved)
            #expect(saved == Talker.text(talker.words))
        }
    }

    @Test func aModelThatStaysAwayKeepsTheRecordingToTryAgain() async throws {
        let talker = Talker(words: 12)
        let fixture = TranscriptionFixture(models: [OCTranscriptionClientTests.row()]) { try Talker.transcript(of: $0) }
        fixture.reloading.withLock { $0 = true }
        var draft = ""
        try await fixture.withClient { client in
            let service = client.dictation(directory: fixture.directory)
            let dictation = OCDictation(control: OCDictationControl(recorder: talker, liveInterval: .milliseconds(5)))
            dictation.start(scope: scope, to: .init(text: Binding(get: { draft }, set: { draft = $0 }), save: { true }, send: nil),
                            resolve: service.resolve, transcribe: service.transcribe, probe: service.probe)
            await dictation.control.operation?.value
            while !talker.finished { try await Task.sleep(for: .milliseconds(5)) }
            dictation.leave()
            await dictation.settled()
            let message = try #require(OCTranscriptionError.modelLoading.errorDescription)
            #expect(dictation.issue?.contains(message) == true)
            #expect(dictation.control.canRetry)

            fixture.reloading.withLock { $0 = false }
            dictation.retry()
            await dictation.settled()
            #expect(dictation.issue == nil)
            #expect(draft == Talker.text(talker.words))
        }
    }

    @Test func aRemovedModelSaysSoAtOnce() async throws {
        let recorder = StubDictationRecorder()
        let fixture = TranscriptionFixture(models: [OCTranscriptionClientTests.row()])
        fixture.configured.withLock { $0 = false }
        try await fixture.withClient { client in
            let service = client.dictation(directory: fixture.directory)
            let control = OCDictationControl(recorder: recorder)
            control.start(scope: scope, resolve: service.resolve, transcribe: service.transcribe, probe: service.probe)
            await control.operation?.value
            #expect(recorder.starts == 0)
            #expect(control.outcome?.result == .failure(OCTranscriptionError.modelUnavailable.localizedDescription))
        }
    }
}
#endif