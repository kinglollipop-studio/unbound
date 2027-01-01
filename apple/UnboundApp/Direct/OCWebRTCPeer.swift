import AVFoundation
import Foundation
@preconcurrency import LiveKitWebRTC
import OpenCodeKit

/// WebRTC owns the device, volume and echo reference. Capture is read-only.
private final class OCWebRTCFeedback: NSObject, LKRTCAudioCustomProcessingDelegate {
    private let mixer: OCCallFeedbackMixer
    private let side: OCCallFeedback.Side

    init(mixer: OCCallFeedbackMixer, side: OCCallFeedback.Side) {
        self.mixer = mixer
        self.side = side
    }

    func audioProcessingInitialize(sampleRate: Int, channels: Int) { mixer.resetAudio(keepNotice: true) }
    func audioProcessingRelease() { mixer.resetAudio(keepNotice: true) }

    func audioProcessingProcess(audioBuffer: LKRTCAudioBuffer) {
        let frames = audioBuffer.frames
        guard frames > 0, (1...2).contains(audioBuffer.channels) else { return }
        let first = audioBuffer.rawBuffer(forChannel: 0)
        let second = audioBuffer.channels == 2 ? audioBuffer.rawBuffer(forChannel: 1) : nil
        // The SDK's planar Float samples use the int16 scale and arrive in 10 ms blocks.
        var energy: Float = 0
        for index in 0..<frames {
            let peak = max(abs(first[index]), abs(second?[index] ?? 0))
            energy += peak * peak
        }
        let now = ContinuousClock.now
        mixer.observeLevel(side, rms: (energy / Float(frames)).squareRoot() / 32_768, at: now)
        guard case .output = side else { return }
        mixer.render(frames: frames, rate: frames * 100, at: now) { index, sample in
            let value = sample * 32_768
            first[index] = min(32_767, max(-32_768, first[index] + value))
            if let second { second[index] = min(32_767, max(-32_768, second[index] + value)) }
        }
    }
}

/// A single full-duplex audio exchange and its ordered Realtime event channel.
@MainActor
final class OCWebRTCPeer: NSObject, OCLiveAudioPeer {
    private enum State {
        case idle, preparing, prepared, connecting, connected, closed
    }

    private enum Issue: LocalizedError {
        case microphoneDenied, peerUnavailable, missingOffer
        case invalidAnswer, channelUnavailable, audioSessionInUse

        var errorDescription: String? {
            switch self {
            case .microphoneDenied: "Allow microphone access in Settings to use GPT-Live."
            case .peerUnavailable: "Couldn’t set up GPT-Live audio."
            case .missingOffer: "Couldn’t create the GPT-Live audio offer."
            case .invalidAnswer: "GPT-Live returned an invalid audio answer."
            case .channelUnavailable: "Couldn’t send an event to GPT-Live."
            case .audioSessionInUse: "Another GPT-Live call is using audio."
            }
        }
    }

    var onEvent: (@MainActor @Sendable (OCLivePeerEvent) -> Void)?
    var isMuted = false {
        didSet { updateMicrophone() }
    }
    var hasMicrophonePermission: Bool { AVAudioApplication.shared.recordPermission == .granted }

    private var state: State = .idle
    private var transportGeneration: UInt64 = 0
    private var factory: LKRTCPeerConnectionFactory?
    private var connection: LKRTCPeerConnection?
    private var sender: LKRTCRtpSender?
    private var microphone: LKRTCAudioTrack?
    private var audioStopped = false
    private var events: LKRTCDataChannel?
    private var disconnectCheck: Task<Void, Never>?
    private var feedbackMixer: OCCallFeedbackMixer?
    private var feedbackCapture: OCWebRTCFeedback?
    private var feedbackRender: OCWebRTCFeedback?
    #if os(iOS)
    private static var audioSessionOwner: ObjectIdentifier?
    private var audioSetup: AudioSetup?
    private var hasAudioActivationLease = false
    private var routeCheck: Task<Void, Never>?
    private var routeNeedsAvailabilityCheck = false
    #endif

    func configureFeedback(enabled: Bool) {
        guard state == .idle else { return }
        feedbackMixer = enabled ? OCCallFeedbackMixer() : nil
        feedbackMixer?.setInputMuted(isMuted)
        feedbackMixer?.setOutputAllowed(false)
    }

    func feedback(_ event: OCLiveFeedbackEvent) {
        guard !audioStopped, let feedbackMixer else { return }
        switch event {
        case .admitted:
            feedbackMixer.setWorking(true)
            feedbackMixer.offer(.received)
        case let .workPending(pending):
            feedbackMixer.setWorking(pending)
        case let .answering(pending):
            feedbackMixer.setWorking(pending)
            feedbackMixer.resetAudio(keepNotice: true)
        case .failed:
            feedbackMixer.offer(.finished)
        }
    }

    private func makeFactory() -> LKRTCPeerConnectionFactory {
        guard let feedbackMixer else { return .init(encoderFactory: nil, decoderFactory: nil) }
        let capture = OCWebRTCFeedback(mixer: feedbackMixer, side: .input)
        let render = OCWebRTCFeedback(mixer: feedbackMixer, side: .output)
        feedbackCapture = capture
        feedbackRender = render
        let processing = LKRTCDefaultAudioProcessingModule(config: nil,
            capturePostProcessingDelegate: capture, renderPreProcessingDelegate: render)
        return .init(audioDeviceModuleType: .platformDefault, bypassVoiceProcessing: false,
                     encoderFactory: nil, decoderFactory: nil, audioProcessingModule: processing)
    }

    func prepare() async throws -> String {
        guard state == .idle else { throw Issue.peerUnavailable }
        state = .preparing
        let generation = transportGeneration
        try checkOpen(generation)
        let permitted = await AVAudioApplication.requestRecordPermission()
        try checkOpen(generation)
        guard permitted else { throw Issue.microphoneDenied }
        #if os(iOS)
        try prepareAudioSession()
        #endif

        let factory = self.factory ?? makeFactory()
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherOnce
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let connection = factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw Issue.peerUnavailable
        }
        self.factory = factory
        self.connection = connection

        // The sender can negotiate both directions before attaching a microphone.
        let audio = LKRTCRtpTransceiverInit()
        audio.direction = .sendRecv
        audio.streamIds = ["gpt-live"]
        let channel = LKRTCDataChannelConfiguration()
        channel.isOrdered = true
        channel.maxRetransmits = -1
        channel.maxPacketLifeTime = -1
        guard let transceiver = connection.addTransceiver(of: .audio, init: audio),
              let events = connection.dataChannel(forLabel: "oai-events", configuration: channel) else {
            throw Issue.peerUnavailable
        }
        sender = transceiver.sender
        self.events = events
        events.delegate = self

        do {
            let offer = try await connection.offer(for: constraints)
            try checkOpen(generation)
            try await connection.setLocalDescription(offer)
            try checkOpen(generation)
        } catch {
            try checkOpen(generation)
            throw Issue.missingOffer
        }

        // The offer is submitted once, after the candidates are in its SDP.
        try await wait(timeout: .seconds(10), generation: generation) {
            connection.iceGatheringState == .complete
        }
        try checkOpen(generation)
        guard let sdp = connection.localDescription?.sdp, !sdp.isEmpty else { throw Issue.missingOffer }
        state = .prepared
        return sdp
    }

    func connect(answer: String) async throws {
        guard state == .prepared, let connection, let events else {
            throw Issue.peerUnavailable
        }
        state = .connecting
        let generation = transportGeneration
        try checkOpen(generation)
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Issue.invalidAnswer
        }
        do {
            try await connection.setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: answer))
        } catch {
            try checkOpen(generation)
            throw Issue.invalidAnswer
        }
        try await wait(timeout: .seconds(15), generation: generation) { events.readyState == .open }

        try checkOpen(generation)
    }

    func startAudio() throws {
        // Negotiate without a capture track. Don’t start a replacement’s microphone
        // or playout on iOS until this transport and its provider session are both ready.
        guard state == .connecting, !audioStopped, let factory, let sender, events?.readyState == .open else {
            throw Issue.peerUnavailable
        }
        let track = factory.audioTrack(withTrackId: "microphone")
        track.isEnabled = false
        microphone = track
        sender.track = track
        guard sender.track?.isEqual(track) == true else { throw Issue.peerUnavailable }
        #if os(iOS)
        try acquireAudioActivationLease()
        #endif
        state = .connected
        updateMicrophone()
        #if os(iOS)
        LKRTCAudioSession.sharedInstance().isAudioEnabled = true
        #endif
    }

    func send(_ json: String) throws {
        guard let events, events.readyState == .open,
              events.sendData(LKRTCDataBuffer(data: Data(json.utf8), isBinary: false)) else {
            throw Issue.channelUnavailable
        }
    }

    func stopAudio() {
        isMuted = true
        guard !audioStopped else { return }
        audioStopped = true
        feedbackMixer?.setWorking(false)
        feedbackMixer?.setOutputAllowed(false)
        sender?.track = nil
        microphone = nil
        connection?.receivers.forEach { $0.track?.isEnabled = false }
        #if os(iOS)
        routeCheck?.cancel()
        routeCheck = nil
        if audioSetup != nil {
            // Keep manual audio mode until WebRTC releases the shared audio unit.
            LKRTCAudioSession.sharedInstance().isAudioEnabled = false
        }
        #endif
    }

    @discardableResult
    func resetTransportForReconnect() -> Bool {
        guard state != .closed, !audioStopped else { return false }
        clearTransport()
        state = .idle
        return true
    }

    private func clearTransport() {
        transportGeneration &+= 1
        isMuted = true
        feedbackMixer?.setWorking(false)
        feedbackMixer?.setOutputAllowed(false)
        #if os(iOS)
        if audioSetup != nil { LKRTCAudioSession.sharedInstance().isAudioEnabled = false }
        #endif
        disconnectCheck?.cancel()
        disconnectCheck = nil
        microphone?.isEnabled = false
        sender?.track = nil
        events?.delegate = nil
        events?.close()
        connection?.delegate = nil
        connection?.close()
        microphone = nil
        sender = nil
        events = nil
        connection = nil
    }

    func close() {
        guard state != .closed else { return }
        clearTransport()
        state = .closed
        onEvent = nil
        factory = nil
        feedbackCapture = nil
        feedbackRender = nil
        feedbackMixer = nil
        #if os(iOS)
        routeCheck?.cancel()
        routeCheck = nil
        restoreAudioSession()
        #endif
    }

    private func checkOpen(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard state != .closed, generation == transportGeneration else { throw CancellationError() }
    }

    private func wait(timeout: Duration, generation: UInt64, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            try checkOpen(generation)
            if ready() { return }
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func updateMicrophone() {
        microphone?.isEnabled = state == .connected && !audioStopped && !isMuted && hasMicrophonePermission
        feedbackMixer?.setInputMuted(isMuted)
        updateFeedbackOutput()
    }

    private func updateFeedbackOutput() {
        guard let feedbackMixer else { return }
        var allowed = state == .connected && !audioStopped && microphone != nil
            && hasMicrophonePermission && connection?.connectionState == .connected
        #if os(iOS)
        let route = LKRTCAudioSession.sharedInstance().currentRoute
        allowed = allowed && routeCheck == nil && !route.inputs.isEmpty && !route.outputs.isEmpty
        #endif
        feedbackMixer.setOutputAllowed(allowed)
    }

    private func terminate(_ event: OCLivePeerEvent) {
        isMuted = true
        feedbackMixer?.setOutputAllowed(false)
        onEvent?(event)
    }

    private func connectionDidChange() {
        guard let connection, state == .connecting || state == .connected else { return }
        updateFeedbackOutput()
        switch connection.connectionState {
        case .failed, .closed:
            transportClosed()
        case .disconnected:
            feedbackMixer?.resetAudio()
            if disconnectCheck == nil { checkTransport(after: .seconds(5), terminal: false) }
        default:
            if events?.readyState != .closed {
                disconnectCheck?.cancel()
                disconnectCheck = nil
            }
        }
    }

    private func transportClosed() {
        isMuted = true
        // Let the ordered channel’s final provider event win over transport state callbacks.
        checkTransport(after: .milliseconds(150), terminal: true)
    }

    private func checkTransport(after delay: Duration, terminal: Bool) {
        disconnectCheck?.cancel()
        let generation = transportGeneration
        disconnectCheck = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, generation == transportGeneration else { return }
            disconnectCheck = nil
            if terminal || connection?.connectionState == .disconnected { terminate(.disconnected) }
        }
    }

    isolated deinit {
        close()
    }
}

extension OCWebRTCPeer: LKRTCPeerConnectionDelegate, LKRTCDataChannelDelegate {
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connection === peerConnection else { return }
            self.connectionDidChange()
        }
    }

    nonisolated func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
        guard dataChannel.readyState == .closed else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, events === dataChannel else { return }
            // ICE may still report connected when the data path closes on a network change.
            transportClosed()
        }
    }

    nonisolated func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        guard let message = String(data: buffer.data, encoding: .utf8) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, events === dataChannel, state == .connecting || state == .connected else { return }
            onEvent?(.data(message))
        }
    }

    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange state: LKRTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange state: LKRTCIceConnectionState) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange state: LKRTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}
}

#if os(iOS)
extension OCWebRTCPeer: LKRTCAudioSessionDelegate {
    private struct AudioSetup {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
        let webRTC: LKRTCAudioSessionConfiguration
        let manual: Bool
        let enabled: Bool
    }

    private static let callOptions: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .defaultToSpeaker]

    private func prepareAudioSession() throws {
        if Self.audioSessionOwner == ObjectIdentifier(self), audioSetup != nil { return }
        guard Self.audioSessionOwner == nil else { throw Issue.audioSessionInUse }
        Self.audioSessionOwner = ObjectIdentifier(self)
        let rtc = LKRTCAudioSession.sharedInstance()
        let audio = rtc.session
        audioSetup = AudioSetup(category: audio.category, mode: audio.mode, options: audio.categoryOptions,
                                webRTC: LKRTCAudioSessionConfiguration.webRTC(),
                                manual: rtc.useManualAudio, enabled: rtc.isAudioEnabled)
        let config = LKRTCAudioSessionConfiguration()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.categoryOptions = Self.callOptions
        LKRTCAudioSessionConfiguration.setWebRTC(config)
        rtc.add(self)
        rtc.useManualAudio = true
        rtc.isAudioEnabled = false
    }

    private func acquireAudioActivationLease() throws {
        guard !hasAudioActivationLease else { return }
        let rtc = LKRTCAudioSession.sharedInstance()
        rtc.lockForConfiguration()
        defer { rtc.unlockForConfiguration() }
        let audio = rtc.session
        if audio.category != .playAndRecord || audio.mode != .voiceChat || audio.categoryOptions != Self.callOptions {
            try rtc.setCategory(.playAndRecord, mode: .voiceChat, options: Self.callOptions)
        }
        try rtc.setActive(true)
        hasAudioActivationLease = true
    }

    private func restoreAudioSession() {
        guard Self.audioSessionOwner == ObjectIdentifier(self) else { return }
        defer { Self.audioSessionOwner = nil }
        guard let audioSetup else { return }
        self.audioSetup = nil
        let rtc = LKRTCAudioSession.sharedInstance()
        rtc.remove(self)
        rtc.isAudioEnabled = false
        LKRTCAudioSessionConfiguration.setWebRTC(audioSetup.webRTC)

        // WebRTC balances its own activation. Restore settings after it
        // releases the device and while its call category is still selected.
        rtc.lockForConfiguration()
        if hasAudioActivationLease {
            try? rtc.setActive(false)
            hasAudioActivationLease = false
        }
        let audio = rtc.session
        if !rtc.isActive, rtc.activationCount == 0, rtc.webRTCSessionCount == 0,
           audio.category == .playAndRecord, audio.mode == .voiceChat, audio.categoryOptions == Self.callOptions {
            try? rtc.setCategory(audioSetup.category, mode: audioSetup.mode, options: audioSetup.options)
        }
        rtc.unlockForConfiguration()
        rtc.isAudioEnabled = audioSetup.enabled
        rtc.useManualAudio = audioSetup.manual
    }

    private func audioInterrupted() {
        guard audioSetup != nil, !audioStopped else { return }
        terminate(.interruption)
    }

    private func audioRouteChanged(checkForInterruption: Bool) {
        guard audioSetup != nil, !audioStopped else { return }
        if feedbackMixer == nil, !checkForInterruption { return }
        routeNeedsAvailabilityCheck = routeNeedsAvailabilityCheck || checkForInterruption
        feedbackMixer?.setOutputAllowed(false)
        routeCheck?.cancel()
        // Let the system and WebRTC switch devices before testing availability.
        routeCheck = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self else { return }
            routeCheck = nil
            let checkForInterruption = routeNeedsAvailabilityCheck
            routeNeedsAvailabilityCheck = false
            // An empty route can be normal before activation. Reconnect keeps its lease.
            guard state != .closed, hasAudioActivationLease else { return }
            let route = LKRTCAudioSession.sharedInstance().currentRoute
            if checkForInterruption && (route.inputs.isEmpty || route.outputs.isEmpty) { audioInterrupted() }
            else { updateFeedbackOutput() }
        }
    }

    nonisolated func audioSessionDidBeginInterruption(_ session: LKRTCAudioSession) {
        DispatchQueue.main.async { [weak self] in self?.audioInterrupted() }
    }

    nonisolated func audioSessionDidChangeRoute(
        _ session: LKRTCAudioSession,
        reason: AVAudioSession.RouteChangeReason,
        previousRoute: AVAudioSessionRouteDescription
    ) {
        let checkForInterruption = reason == .oldDeviceUnavailable || reason == .noSuitableRouteForCategory
        DispatchQueue.main.async { [weak self] in self?.audioRouteChanged(checkForInterruption: checkForInterruption) }
    }

    nonisolated func audioSessionMediaServerTerminated(_ session: LKRTCAudioSession) {
        DispatchQueue.main.async { [weak self] in self?.audioInterrupted() }
    }

    nonisolated func audioSessionMediaServerReset(_ session: LKRTCAudioSession) {
        DispatchQueue.main.async { [weak self] in self?.audioInterrupted() }
    }

    nonisolated func audioSession(_ session: LKRTCAudioSession, audioUnitStartFailedWithError error: any Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, audioSetup != nil, !audioStopped else { return }
            terminate(.interruption)
        }
    }
}
#endif
