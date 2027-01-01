import AVFAudio
import Foundation

/// The Watch's microphone and speaker during a call.
@MainActor
final class WatchCallAudio {
    /// Both directions use the voice model's own format: 24 kHz, one channel, 16 bits.
    nonisolated static let rate = 24_000

    /// Microphone audio, about ten times a second.
    let microphone: AsyncStream<Data>
    var onInterruption: (() -> Void)?
    var onRouteChange: (() -> Void)?

    private let feed: AsyncStream<Data>.Continuation
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
    private var queued = 0
    private var turn = 0
    private var startedAt: Date?
    private var endedAt = Date.distantPast
    private var observers: [any NSObjectProtocol] = []
    private var tapped = false
    private var processedGraph = false
    private var captureRoute: Route?
    private var feedbackMixer: OCCallFeedbackMixer?

    private struct Route: Equatable {
        let inputs: [String]
        let outputs: [String]
        let kind: WatchCallGreeting.Output
        let usesSpeaker: Bool

        init(_ route: AVAudioSessionRouteDescription) {
            inputs = route.inputs.map(\.uid)
            outputs = route.outputs.map(\.uid)
            usesSpeaker = route.outputs.contains { $0.portType == .builtInSpeaker }
            if outputs.count == 1, let port = route.outputs.first?.portType {
                switch port {
                case .builtInSpeaker: kind = .speaker
                case .headphones, .bluetoothHFP: kind = .headphones
                default: kind = .other
                }
            } else {
                kind = .other
            }
        }
    }

    init() {
        // Old sound is worthless in a conversation, so a slow connection drops it.
        (microphone, feed) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(20))
    }

    var isPlaying: Bool { queued > 0 }

    var canGreet: Bool { canGreet(over: Route(AVAudioSession.sharedInstance().currentRoute)) }

    private var voiceProcessingEnabled: Bool {
        engine.inputNode.isVoiceProcessingEnabled && engine.outputNode.isVoiceProcessingEnabled
    }

    private func canGreet(over route: Route) -> Bool {
        let captureMatchesRoute = tapped && engine.isRunning && !route.inputs.isEmpty && captureRoute == route
        return WatchCallGreeting.supportsCapture(route: route.kind, captureMatchesRoute: captureMatchesRoute,
                                                 voiceProcessing: processedGraph && voiceProcessingEnabled)
    }

    /// Retain the old echo gate on any built-in-speaker route without confirmed voice processing.
    var hearsItself: Bool {
        let route = Route(AVAudioSession.sharedInstance().currentRoute)
        return route.usesSpeaker && !canGreet(over: route)
            && (isPlaying || Date.now.timeIntervalSince(endedAt) < 0.35)
    }

    /// How much of the current reply was heard, in milliseconds.
    var playedMilliseconds: Int { startedAt.map { max(0, Int(Date.now.timeIntervalSince($0) * 1000)) } ?? 0 }

    func start(feedbackEnabled: Bool) async throws {
        try Task.checkCancellation()
        feedbackMixer = feedbackEnabled ? OCCallFeedbackMixer() : nil
        suspendFeedback()
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, policy: .default, options: [.allowBluetoothHFP])
        try await activate()
        try Task.checkCancellation()
        let route = Route(AVAudioSession.sharedInstance().currentRoute)
        if route.kind == .speaker, !route.inputs.isEmpty {
            do {
                // A stopped graph can negotiate the voice-processing I/O unit before we tap its format.
                try engine.inputNode.setVoiceProcessingEnabled(true)
                guard voiceProcessingEnabled else { throw OCError("Voice processing isn’t available on this route.") }
                processedGraph = true
                try connectAndListen()
            } catch {
                // Even a failed setup may have changed the I/O nodes. Start the ordinary graph fresh.
                try fallBackToUnprocessedGraph()
            }
        } else {
            try connectAndListen()
        }
        observe()
    }

    private func connectAndListen() throws {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        if let feedbackMixer {
            let cue = feedbackMixer.sourceNode(format: format)
            engine.attach(cue)
            do {
                if #available(watchOS 27, *) {
                    try engine.connectNode(cue, to: engine.mainMixerNode, format: format)
                } else {
                    engine.connect(cue, to: engine.mainMixerNode, format: format)
                }
                try listen()
                return
            } catch {
                // An optional cue graph must never be what keeps the microphone from starting.
                closeGraph()
                engine.detach(cue)
                self.feedbackMixer = nil
            }
        }
        try listen()
    }

    private func fallBackToUnprocessedGraph() throws {
        closeGraph()
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        processedGraph = false
        try connectAndListen()
    }

    /// watchOS takes the network away from an app about 35 seconds after its audio became active, even in the
    /// middle of a call. Activating again before that keeps it (Apple FB24377808).
    func activate() async throws {
        guard try await AVAudioSession.sharedInstance().activate(options: []) else {
            throw OCError("The Watch couldn’t start audio for this call.")
        }
    }

    private func listen() throws {
        captureRoute = nil
        let route = Route(AVAudioSession.sharedInstance().currentRoute)
        let input = engine.inputNode
        if tapped {
            input.removeTap(onBus: 0)
            tapped = false
        }
        let hardware = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              let capture = WatchCapture(from: hardware, into: feed, feedback: feedbackMixer) else {
            throw OCError("The microphone isn’t ready. Try again.")
        }
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(hardware.sampleRate / 10), format: hardware, block: capture.tap())
        tapped = true
        engine.prepare()
        try engine.start()
        captureRoute = route
    }

    func play(_ pcm: Data) {
        let count = pcm.count / 2
        guard engine.isRunning, count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { return }
        feedbackMixer?.observe(.output, quiet: false)
        buffer.frameLength = AVAudioFrameCount(count)
        pcm.withUnsafeBytes { bytes in
            for index in 0..<count {
                samples[index] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
            }
        }
        queued += 1
        let turn = turn
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            Task { @MainActor in self?.played(turn) }
        }
        if !player.isPlaying { player.play() }
        if startedAt == nil { startedAt = .now }
    }

    private func played(_ turn: Int) {
        guard turn == self.turn, queued > 0 else { return }
        queued -= 1
        if queued == 0 { endedAt = .now }
    }

    /// A new reply is counted from its own start.
    func beginReply() { startedAt = nil }

    func hush() {
        resetFeedback()
        turn += 1
        if queued > 0 { endedAt = .now }
        queued = 0
        startedAt = nil
        player.stop()
    }

    func stop() {
        stopObserving()
        suspendFeedback()
        hush()
        closeGraph()
        feedbackMixer = nil
        feed.finish()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func playFeedback(_ cue: OCCallFeedback.Cue) {
        feedbackMixer?.offer(cue)
    }

    func feedbackWorkPending(_ pending: Bool) {
        feedbackMixer?.setWorking(pending)
    }

    func resetFeedback() { feedbackMixer?.resetAudio(keepNotice: true) }

    func setFeedbackInputMuted(_ muted: Bool) { feedbackMixer?.setInputMuted(muted) }

    func setFeedbackCallerSpeaking(_ speaking: Bool) { feedbackMixer?.setCallerSpeaking(speaking) }

    private func suspendFeedback() { feedbackMixer?.setOutputAllowed(false) }

    func observeFeedbackOutput() {
        guard let feedbackMixer else { return }
        let captureReady = canGreet
        feedbackMixer.setOutputAllowed(captureReady)
        if captureReady { feedbackMixer.observe(.output, quiet: !isPlaying) }
    }

    private func closeGraph() {
        captureRoute = nil
        if tapped { engine.inputNode.removeTap(onBus: 0) }
        tapped = false
        engine.stop()
    }

    private func stopObserving() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    private func observe() {
        stopObserving()
        let center = NotificationCenter.default
        let engineID = ObjectIdentifier(engine)
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
                MainActor.assumeIsolated { if began { self?.onInterruption?() } }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let captureRoute = self.captureRoute,
                          captureRoute != Route(AVAudioSession.sharedInstance().currentRoute) else { return }
                    self.captureRoute = nil
                    self.suspendFeedback()
                    self.onRouteChange?()
                }
            },
            // Headphones came or went, so the microphone's format can differ.
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, ObjectIdentifier(self.engine) == engineID, self.tapped else { return }
                    self.captureRoute = nil
                    self.suspendFeedback()
                    self.hush()
                    self.onRouteChange?()
                    do {
                        try self.listen()
                    } catch {
                        guard self.processedGraph else {
                            self.onInterruption?()
                            return
                        }
                        // AVAudioEngine must not be deallocated from its configuration notification handler.
                        Task { @MainActor [weak self] in
                            guard let self, ObjectIdentifier(self.engine) == engineID,
                                  !self.observers.isEmpty, self.captureRoute == nil else { return }
                            self.stopObserving()
                            do {
                                try self.fallBackToUnprocessedGraph()
                                self.observe()
                            } catch { self.onInterruption?() }
                        }
                    }
                }
            },
        ]
    }
}

/// Runs on the audio thread, one buffer at a time.
private final class WatchCapture: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let output: AVAudioFormat
    private let feed: AsyncStream<Data>.Continuation
    private let feedback: OCCallFeedbackMixer?

    init?(from input: AVAudioFormat, into feed: AsyncStream<Data>.Continuation, feedback: OCCallFeedbackMixer?) {
        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(WatchCallAudio.rate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        converter.downmix = true
        self.output = output
        self.converter = converter
        self.feed = feed
        self.feedback = feedback
    }

    func tap() -> AVAudioNodeTapBlock { { [self] buffer, _ in convert(buffer) } }

    private func convert(_ buffer: AVAudioPCMBuffer) {
        let frames = AVAudioFrameCount((Double(buffer.frameLength) * output.sampleRate / buffer.format.sampleRate).rounded(.up)) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: frames) else { return }
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = buffer
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            guard let next = pending else { status.pointee = .noDataNow; return nil }
            pending = nil
            status.pointee = .haveData
            return next
        }
        guard error == nil, converted.frameLength > 0, let samples = converted.int16ChannelData?[0] else { return }
        if let feedback {
            let count = Int(converted.frameLength)
            let windows = max(1, count / (WatchCallAudio.rate / 100))
            var loudest: Float = 0
            for window in 0..<windows {
                // Keep windows even so a short converter tail cannot look like a spike.
                let start = window * count / windows
                let end = (window + 1) * count / windows
                var energy: Float = 0
                for index in start..<end {
                    let sample = Float(samples[index])
                    energy += sample * sample
                }
                loudest = max(loudest, energy / Float(end - start))
            }
            feedback.observeLevel(.input, rms: loudest.squareRoot() / 32_768)
        }
        feed.yield(Data(bytes: samples, count: Int(converted.frameLength) * 2))
    }
}
