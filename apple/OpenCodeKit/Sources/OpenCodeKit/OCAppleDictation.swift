#if os(iOS) || os(macOS)
import AVFoundation
import Speech

/// Uses only Apple's on-device transcribers and the same captured clips as server dictation.
@MainActor
final class OCAppleDictation {
    private enum Engine {
        case speech(Locale)
        case dictation(Locale)

        var module: any SpeechModule {
            switch self {
            case .speech(let locale): SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            case .dictation(let locale): DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
            }
        }
    }

    private var engine: Engine?

    func prepare() async throws {
        guard engine == nil else { return }
        let selected = try await supportedEngine()
        do {
            if let download = try await AssetInventory.assetInstallationRequest(supporting: [selected.module]) {
                try await download.downloadAndInstall()
            }
        } catch {
            try Task.checkCancellation()
            throw OCTranscriptionError.appleUnavailable
        }
        try Task.checkCancellation()
        engine = selected
    }

    /// See if there are assets to install without downloading anything or recording.
    func needsDownload() async throws -> Bool {
        let selected = try await supportedEngine()
        return try await AssetInventory.assetInstallationRequest(supporting: [selected.module]) != nil
    }

    private func supportedEngine() async throws -> Engine {
        let locale = Locale.current
        if SpeechTranscriber.isAvailable, let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            return .speech(supported)
        } else if let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            return .dictation(supported)
        } else {
            throw OCTranscriptionError.appleLanguageUnavailable
        }
    }

    func transcribe(_ wav: Data) async throws -> String {
        guard let engine else { throw OCTranscriptionError.appleUnavailable }
        // All dictation work here uses OCVoiceWAV.file, which has a fixed 44-byte header.
        let pcm = wav.dropFirst(44)
        guard !pcm.isEmpty, pcm.count % 2 == 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2)),
              let samples = buffer.int16ChannelData?.pointee else { throw OCTranscriptionError.invalidAudio }
        buffer.frameLength = buffer.frameCapacity
        _ = pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: pcm.count))
        let module = engine.module
        let modules = [module]
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: format) else {
            throw OCTranscriptionError.appleUnavailable
        }
        let converter = AnalyzerInputConverter(analyzerFormat: format)
        let inputs = try converter.convert(buffer, at: nil) + converter.flush()
        let (stream, writer) = AsyncStream.makeStream(of: AnalyzerInput.self)
        for input in inputs { writer.yield(input) }
        writer.finish()

        let analyzer = SpeechAnalyzer(modules: modules)
        let words = Task {
            var text = ""
            if let speech = module as? SpeechTranscriber {
                for try await result in speech.results where result.isFinal { text += String(result.text.characters) }
            } else if let dictation = module as? DictationTranscriber {
                for try await result in dictation.results where result.isFinal { text += String(result.text.characters) }
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        defer { words.cancel() }
        do {
            let text = try await withTaskCancellationHandler {
                try await analyzer.start(inputSequence: stream)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                return try await words.value
            } onCancel: {
                words.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
            try Task.checkCancellation()
            guard !text.isEmpty else { throw OCTranscriptionError.noSpeech }
            return text
        } catch {
            await analyzer.cancelAndFinishNow()
            try Task.checkCancellation()
            if let error = error as? OCTranscriptionError { throw error }
            throw OCTranscriptionError.appleUnavailable
        }
    }
}
#endif
