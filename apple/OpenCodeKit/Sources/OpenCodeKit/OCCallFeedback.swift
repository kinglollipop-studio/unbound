import AVFAudio
import Darwin
import Foundation
import Synchronization

/// Cues are optional playout, not conversation audio or evidence that a request arrived.
public struct OCCallFeedback {
    public enum Cue: String, Sendable { case received, working, finished }
    public enum Side: Sendable { case input, output }

    private struct Signal {
        var last: ContinuousClock.Instant?
        var quietSince: ContinuousClock.Instant?

        mutating func observe(quiet: Bool, at now: ContinuousClock.Instant) {
            if !quiet { quietSince = nil }
            else if quietSince == nil || last.map({ now - $0 > .milliseconds(200) }) != false { quietSince = now }
            last = now
        }

        func isQuiet(at now: ContinuousClock.Instant) -> Bool {
            guard let last, let quietSince else { return false }
            return now - last <= .milliseconds(200) && now - quietSince >= .milliseconds(350)
        }
    }

    private var input = Signal()
    private var output = Signal()
    private var notices: [Cue: ContinuousClock.Instant] = [:]
    private var nextWorking: ContinuousClock.Instant?
    public var isWorking: Bool { nextWorking != nil }

    public init() {}

    public mutating func offer(_ cue: Cue, at now: ContinuousClock.Instant) {
        // Coalesce repeats without moving the earliest deadline, but keep admission and failure distinct.
        if cue != .working, notices[cue] == nil { notices[cue] = now + .seconds(3) }
    }

    public mutating func setWorking(_ working: Bool, at now: ContinuousClock.Instant) {
        if working {
            if nextWorking == nil { nextWorking = now + .seconds(8) }
        } else {
            nextWorking = nil
        }
    }

    public mutating func observe(_ side: Side, quiet: Bool, at now: ContinuousClock.Instant) {
        switch side {
        case .input: input.observe(quiet: quiet, at: now)
        case .output: output.observe(quiet: quiet, at: now)
        }
    }

    public func canPlay(at now: ContinuousClock.Instant, inputMuted: Bool = false) -> Bool {
        (inputMuted || input.isQuiet(at: now)) && output.isQuiet(at: now)
    }

    public mutating func take(at now: ContinuousClock.Instant, inputMuted: Bool = false) -> Cue? {
        guard let cue = nextCue(at: now, inputMuted: inputMuted) else { return nil }
        started(cue, at: now)
        return cue
    }

    func nextCue(at now: ContinuousClock.Instant, inputMuted: Bool = false, callerSpeaking: Bool = false) -> Cue? {
        guard outputIsQuiet(at: now) else { return nil }
        let callerQuiet = inputIsQuiet(at: now, muted: inputMuted, speaking: callerSpeaking)
        if notices[.finished] != nil, callerQuiet || ignoresInput(.finished, at: now) { return .finished }
        if notices[.received] != nil, callerQuiet || ignoresInput(.received, at: now) { return .received }
        guard let nextWorking, now >= nextWorking else { return nil }
        return callerQuiet || ignoresInput(.working, at: now) ? .working : nil
    }

    func ignoresInput(_ cue: Cue, at now: ContinuousClock.Instant) -> Bool {
        let deadline = cue == .working ? nextWorking.map { $0 + .seconds(4) } : notices[cue]
        return deadline.map { now >= $0 } ?? false
    }

    func inputIsQuiet(at now: ContinuousClock.Instant, muted: Bool, speaking: Bool) -> Bool {
        muted || (!speaking && input.isQuiet(at: now))
    }

    func outputIsQuiet(at now: ContinuousClock.Instant) -> Bool { output.isQuiet(at: now) }

    mutating func started(_ cue: Cue, at now: ContinuousClock.Instant) {
        if cue == .working { nextWorking = now + .seconds(16) }
        else { notices[cue] = nil }
    }

    public mutating func resetAudio(at now: ContinuousClock.Instant, keepNotice: Bool = false) {
        loseInput()
        loseOutput()
        if !keepNotice {
            notices.removeAll(keepingCapacity: true)
            if isWorking { nextWorking = now + .seconds(8) }
        }
    }

    mutating func loseInput() { input = Signal() }
    mutating func loseOutput() { output = Signal() }
}

/// Use an RMS envelope, not individual peaks. Only a sustained, stable level can
/// become the room floor; a syllable or a louder, varying voice cannot raise it.
private struct OCCallRoomNoise {
    private var floor: Float = 0
    private var candidate: (level: Float, since: ContinuousClock.Instant, last: ContinuousClock.Instant)?

    mutating func isQuiet(_ level: Float, at now: ContinuousClock.Instant) -> Bool {
        if level <= max(0.006, floor * 1.2) {
            // Follow a quieter room without learning louder speech as silence.
            if level < floor { floor += (level - floor) * 0.1 }
            candidate = nil
            return true
        }
        guard level <= 0.08 else { candidate = nil; return false }
        if let candidate, now - candidate.last <= .milliseconds(200),
           max(candidate.level, level) <= min(candidate.level, level) * 1.15 {
            // The room estimate only helps cues play early; the deadlines don't depend on it.
            if now - candidate.since >= .milliseconds(floor == 0 ? 425 : 1_800) {
                floor = min(candidate.level, level)
                self.candidate = nil
                return true
            }
            self.candidate?.last = now
        } else {
            candidate = (level, now, now)
        }
        return false
    }
}

/// The same short PCM assets play through the call’s existing output on each device.
public final class OCCallFeedbackMixer: Sendable {
    typealias Cue = OCCallFeedback.Cue
    private static let sourceRate = 24_000
    private struct State {
        var policy = OCCallFeedback()
        var cue: Cue?
        var ignoresInput = false
        var position: Double = 0
    }

    private let samples: [Cue: [Float]]
    private let state = Mutex(State())
    private let roomNoise = Mutex(OCCallRoomNoise())
    private let inputMuted = Atomic(false)
    private let callerSpeaking = Atomic(false)
    private let outputAllowed = Atomic(true)
    private let inputInterrupted = Atomic(false)
    private let outputInterrupted = Atomic(false)

    init(samples: [Cue: [Float]]) { self.samples = samples }

    public convenience init?(bundle: Bundle = .main) {
        var samples: [Cue: [Float]] = [:]
        for cue in [Cue.received, .working, .finished] {
            guard let url = bundle.url(forResource: cue.rawValue, withExtension: "wav", subdirectory: "CallFeedback"),
                  let file = try? AVAudioFile(forReading: url), file.processingFormat.channelCount == 1,
                  file.processingFormat.sampleRate == Double(Self.sourceRate), (1...24_000).contains(file.length),
                  let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
                  (try? file.read(into: pcm)) != nil, let channel = pcm.floatChannelData?[0] else { return nil }
            samples[cue] = Array(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength)))
        }
        self.init(samples: samples)
    }

    public func offer(_ cue: OCCallFeedback.Cue, at now: ContinuousClock.Instant = .now) {
        state.withLock { $0.policy.offer(cue, at: now) }
    }

    public func setWorking(_ working: Bool, at now: ContinuousClock.Instant = .now) {
        state.withLock {
            $0.policy.setWorking(working, at: now)
            if !working, $0.cue == .working { $0.cue = nil }
        }
    }

    public func resetAudio(at now: ContinuousClock.Instant = .now, keepNotice: Bool = false) {
        outputInterrupted.store(true, ordering: .releasing)
        if !keepNotice { roomNoise.withLock { $0 = OCCallRoomNoise() } }
        state.withLock {
            $0.policy.resetAudio(at: now, keepNotice: keepNotice)
            $0.cue = nil
        }
    }

    /// Muting removes only the near-side requirement. Unmute needs fresh near-side audio.
    public func setInputMuted(_ muted: Bool) {
        guard muted != inputMuted.load(ordering: .acquiring) else { return }
        if !muted { inputInterrupted.store(true, ordering: .releasing) }
        state.withLock {
            $0.policy.loseInput()
            callerSpeaking.store(false, ordering: .releasing)
            inputMuted.store(muted, ordering: .releasing)
        }
    }

    /// The Watch also has turn detection. Keep the local gate closed until its matching stop.
    public func setCallerSpeaking(_ speaking: Bool) {
        guard !inputMuted.load(ordering: .acquiring),
              speaking != callerSpeaking.load(ordering: .acquiring) else { return }
        if speaking { inputInterrupted.store(true, ordering: .releasing) }
        state.withLock {
            $0.policy.loseInput()
            callerSpeaking.store(speaking, ordering: .releasing)
        }
    }

    /// Losing the output route revokes eligibility regardless of mute or speech.
    public func setOutputAllowed(_ allowed: Bool, at now: ContinuousClock.Instant = .now) {
        guard allowed != outputAllowed.load(ordering: .acquiring) else { return }
        if !allowed { outputAllowed.store(false, ordering: .releasing) }
        roomNoise.withLock { $0 = OCCallRoomNoise() }
        resetAudio(at: now, keepNotice: true)
        if allowed { outputAllowed.store(true, ordering: .releasing) }
    }

    /// The near signal has a room noise floor; the direct model's rendered PCM has no room mic.
    public func observeLevel(_ side: OCCallFeedback.Side, rms: Float, at now: ContinuousClock.Instant = .now) {
        switch side {
        case .input:
            guard !inputMuted.load(ordering: .acquiring), !callerSpeaking.load(ordering: .acquiring) else { return }
            let quiet = roomNoise.withLockIfAvailable { $0.isQuiet(rms, at: now) } ?? false
            observe(.input, quiet: quiet, at: now)
        case .output:
            observe(.output, quiet: rms <= 0.006, at: now)
        }
    }

    public func observe(_ side: OCCallFeedback.Side, quiet: Bool, at now: ContinuousClock.Instant = .now) {
        if case .input = side, inputMuted.load(ordering: .acquiring) { return }
        if !quiet {
            switch side {
            case .input: inputInterrupted.store(true, ordering: .releasing)
            case .output: outputInterrupted.store(true, ordering: .releasing)
            }
        }
        _ = state.withLockIfAvailable { $0.policy.observe(side, quiet: quiet, at: now) }
    }

    /// Does not hold up real-time audio: contested state or missing frames mean no cue.
    public func render(frames: Int, rate: Int, at now: ContinuousClock.Instant = .now, add: (Int, Float) -> Void) {
        guard frames > 0, rate > 0, outputAllowed.load(ordering: .acquiring) else { return }
        _ = state.withLockIfAvailable { state in
            if outputInterrupted.exchange(false, ordering: .acquiring) {
                state.policy.loseOutput()
                state.cue = nil
                return
            }
            let muted = inputMuted.load(ordering: .acquiring)
            let speaking = callerSpeaking.load(ordering: .acquiring)
            if inputInterrupted.exchange(false, ordering: .acquiring) { state.policy.loseInput() }
            guard state.policy.outputIsQuiet(at: now) else { state.cue = nil; return }
            if !state.ignoresInput, !state.policy.inputIsQuiet(at: now, muted: muted, speaking: speaking) {
                state.cue = nil
            }
            if state.cue == nil {
                guard let cue = state.policy.nextCue(at: now, inputMuted: muted, callerSpeaking: speaking) else { return }
                state.cue = cue
                state.ignoresInput = state.policy.ignoresInput(cue, at: now)
                state.position = 0
            }
            guard let cue = state.cue, let clip = samples[cue] else { state.cue = nil; return }
            let step = Double(Self.sourceRate) / Double(rate)
            for frame in 0..<frames {
                guard !outputInterrupted.load(ordering: .acquiring), outputAllowed.load(ordering: .acquiring),
                      state.ignoresInput || !inputInterrupted.load(ordering: .acquiring) else {
                    state.cue = nil
                    break
                }
                let index = Int(state.position)
                guard index < clip.count else { state.cue = nil; break }
                let next = min(index + 1, clip.count - 1)
                let fraction = Float(state.position - Double(index))
                add(frame, clip[index] + (clip[next] - clip[index]) * fraction)
                // A concurrent speech onset can cancel a reservation before the first sample.
                if state.position == 0 { state.policy.started(cue, at: now) }
                state.position += step
            }
        }
    }

    /// A mono source in the existing Watch graph, with no actor-isolated render callback.
    public func sourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        let rate = Int(format.sampleRate)
        return AVAudioSourceNode(format: format) { @Sendable _, _, frames, audio in
            let buffers = UnsafeMutableAudioBufferListPointer(audio)
            for buffer in buffers {
                if let bytes = buffer.mData { _ = memset(bytes, 0, Int(buffer.mDataByteSize)) }
            }
            guard buffers.count == 1, let bytes = buffers[0].mData else { return 0 }
            let samples = bytes.assumingMemoryBound(to: Float.self)
            let count = min(Int(frames), Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            self.render(frames: count, rate: rate) { samples[$0] = $1 }
            return 0
        }
    }
}
