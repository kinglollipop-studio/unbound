import AVFoundation
import Foundation
import Observation

@MainActor
protocol OCReplySpeechOutput: AnyObject {
    func speak(_ words: String, voiceID: String?, speed: Double, complete: @escaping @MainActor @Sendable () -> Void)
    func stop()
}

/// Listen owns presentation audio, not the app's shared microphone audio session.
@MainActor @Observable
final class OCReplySpeech {
    var automatic: Bool {
        didSet {
            defaults.set(automatic, forKey: key + ".automatic")
            live.reset()
        }
    }
    var voiceID: String? {
        didSet { defaults.set(voiceID, forKey: key + ".voice") }
    }
    var speed: Double {
        didSet { defaults.set(effectiveSpeed, forKey: key + ".speed") }
    }
    static let speeds = 0.5...2.0
    var effectiveSpeed: Double { min(max(speed.isFinite ? speed : 1, Self.speeds.lowerBound), Self.speeds.upperBound) }
    private(set) var playing: String?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var live = OCLiveReplySpeech()
    @ObservationIgnored private var playbackID: UUID?
    @ObservationIgnored private let output: any OCReplySpeechOutput
    private let key: String
    private let defaults: UserDefaults

    init(profile: String, defaults: UserDefaults = .standard, output: (any OCReplySpeechOutput)? = nil) {
        let key = "unbound.listen.preferencesByProfile." + profile
        self.key = key
        self.defaults = defaults
        self.output = output ?? OCAppleReplySpeech()
        automatic = defaults.bool(forKey: key + ".automatic")
        voiceID = defaults.string(forKey: key + ".voice")
        speed = defaults.object(forKey: key + ".speed") as? Double ?? 1
    }

    static func words(in message: OCMessage) -> String {
        guard message.type == "assistant", message.finish != nil, message.raw["error"] == .null else { return "" }
        let reply = OCNormalizedReply(message)
        return message.parts.compactMap { reply.words(in: $0) }.map(OCReplySpeechText.spokenMarkdown)
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func listen(to message: OCMessage) {
        guard foreground else { return }
        let words = Self.words(in: message)
        guard !words.isEmpty else { return }
        stopPlayback()
        speak(words, id: message.id)
    }

    func sceneChanged(active: Bool, background: Bool) {
        foreground = active
        if background { stop() }
        else if !active { forgetLiveTurn() }
    }

    func accept(_ event: OCValue, in visibleSession: String?, canStart: Bool) {
        guard automatic, foreground, canStart, let visibleSession else {
            live.reset()
            return
        }
        // Track the turn while something else is playing, but never queue a
        // reply that finishes while the player or microphone is in use.
        if let reply = live.accept(event, in: visibleSession), playing == nil { speak(reply.words, id: reply.id) }
    }

    func conversationHidden(_ id: String) { live.reset(in: id) }
    func forgetLiveTurn() { live.reset() }

    func stop() {
        live.reset()
        stopPlayback()
    }

    private func stopPlayback() {
        guard playing != nil else { return }
        playbackID = nil
        playing = nil
        output.stop()
    }

    private func speak(_ words: String, id: String) {
        let token = UUID()
        playbackID = token
        playing = id
        output.speak(words, voiceID: voiceID, speed: effectiveSpeed) { [weak self] in
            guard let self, playbackID == token else { return }
            playbackID = nil
            playing = nil
        }
    }
}

@MainActor private final class OCAppleReplySpeech: OCReplySpeechOutput {
    // One delegate and synth per playback: cancellation from an old synth
    // cannot be delivered with the new reply's completion.
    private var active: (id: UUID, synth: AVSpeechSynthesizer, delegate: Delegate)?

    func speak(_ words: String, voiceID: String?, speed: Double, complete: @escaping @MainActor @Sendable () -> Void) {
        let id = UUID()
        let synth = AVSpeechSynthesizer()
        #if os(iOS)
        // Let iOS handle speech mixing and interruptions in a separate session.
        synth.usesApplicationAudioSession = false
        #endif
        let delegate = Delegate { [weak self] in
            guard let self, active?.id == id else { return }
            active = nil
            complete()
        }
        synth.delegate = delegate
        let utterance = AVSpeechUtterance(string: words)
        utterance.voice = voiceID.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate,
                            AVSpeechUtteranceDefaultSpeechRate * Float(speed)))
        active = (id, synth, delegate)
        synth.speak(utterance)
    }

    func stop() {
        guard let old = active else { return }
        active = nil
        old.synth.delegate = nil
        old.synth.stopSpeaking(at: .immediate)
    }

    private nonisolated final class Delegate: NSObject, AVSpeechSynthesizerDelegate {
        let complete: @MainActor @Sendable () -> Void

        init(complete: @escaping @MainActor @Sendable () -> Void) { self.complete = complete }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            Task { @MainActor [complete] in complete() }
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            Task { @MainActor [complete] in complete() }
        }
    }
}
