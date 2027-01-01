import AVFoundation
import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
struct OCVoiceSettingsEditsTests {
    private let initial = OCVoiceSettings(voice: nil, speed: .normal, replyTiming: .normal, style: "")

    @Test func changesWhileSavingKeepTheLatestWholeDraftAndWidgetChoice() async throws {
        let edits = OCVoiceSettingsEdits()
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var writes: [OCVoiceSettingsEdits.Draft] = []
        let save: OCVoiceSettingsEdits.Save = { draft in
            writes.append(draft)
            if writes.count == 1 {
                entered.continuation.yield(())
                for await _ in release.stream { break }
            }
        }

        var first = OCVoiceSettingsEdits.Draft(settings: initial, startIn: .lastVoice)
        first.settings.voice = "cedar"
        let saving = try #require(edits.submit(first, using: save))
        for await _ in entered.stream { break }

        var latest = first
        latest.settings.style = "Be brief."
        #expect(edits.submit(latest, using: save) == nil)
        latest.settings.speed = .faster
        #expect(edits.submit(latest, using: save) == nil)
        #expect(edits.draft == latest)
        #expect(writes == [first])
        release.continuation.yield(())
        await saving.value
        #expect(writes == [first, latest])
        #expect(edits.draft == nil)
        #expect(!edits.saving)
    }

    @Test func failedSaveKeepsTheDraftForAnExplicitRetry() async throws {
        let edits = OCVoiceSettingsEdits()
        var draft = OCVoiceSettingsEdits.Draft(settings: initial, startIn: .everything)
        draft.settings.replyTiming = .quick
        let failed = try #require(edits.submit(draft) { _ in throw OCError("Refused") })
        await failed.value
        #expect(edits.failed)
        #expect(edits.draft == draft)
        #expect(!edits.saving)

        let retried = try #require(edits.retry { #expect($0 == draft) })
        await retried.value
        #expect(edits.draft == nil)
        #expect(!edits.failed)
    }

    @Test func eachVoiceHasADistinctDecodablePreview() throws {
        let voices = OCVoiceOption.all
        #expect(voices.count == 10)
        var recordings = Set<Data>()
        for voice in voices {
            let url = try #require(voice.previewURL, "Missing the \(voice.name) sample.")
            let contents = try Data(contentsOf: url)
            #expect(recordings.insert(contents).inserted, "Duplicate \(voice.name) sample.")
            let clip = try AVAudioPlayer(data: contents)
            #expect((2...8).contains(clip.duration), "\(voice.name) sample duration")
        }
    }
}
